import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart'
    show CloudInventoryConflictException;

import '../../core/shell/refresh.dart';
import '../../core/auth/features.dart';
import '../../core/payments/bank_picker.dart';
import '../../core/theme/app_design.dart';

import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'package:wholesale_pos_app/core/pickers/pickers.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// The POS page: one sale from store, customer and items to payment.
///
/// It is a tab, and the cart empties after every sale. With [swap] it is a
/// pushed page that replaces the waiting goods of an earlier sale, and it pops
/// with `(receiptNumber, notice)`; [notice] is set when the sale was saved but
/// its stock needs the owner's review.
///
/// [SaleRepository.saveSale] checks the lines, deducts the stock and queues the
/// sync in one transaction. Every line is an item stocked in the chosen store.
class SalesScreen extends StatefulWidget {
  final SaleRepository saleRepository;
  final ShiftRepository shiftRepository;

  /// Items and stock of one store. Without it nothing can be sold here.
  final PosInventoryRepository? inventoryRepository;

  /// Customer credit directory. A sale with a loan remainder must name a
  /// credit customer so the debt lands on a real account; without the
  /// repository such sales cannot be posted.
  final CreditRepository? creditRepository;
  final String deviceId;
  final User currentUser;

  /// swap mode: set when this checkout replaces the waiting remainder of
  /// an earlier collect-later sale. Posting calls
  /// [SaleSwapRequest.pickups].swap instead of
  /// [SaleRepository.saveSale].
  final SaleSwapRequest? swap;

  /// ⋮ menu shortcuts (hidden when null).
  final VoidCallback? onOpenSalesHistory;
  final VoidCallback? onOpenPickups;

  /// Fired after every completed sale.
  final VoidCallback? onSaleCompleted;

  const SalesScreen({
    super.key,
    required this.saleRepository,
    required this.shiftRepository,
    this.inventoryRepository,
    this.creditRepository,
    required this.deviceId,
    required this.currentUser,
    this.swap,
    this.onOpenSalesHistory,
    this.onOpenPickups,
    this.onSaleCompleted,
  });

  @override
  SalesScreenState createState() => SalesScreenState();
}

/// One editable sale line: a store-scoped product pick + quantity + price.
class _SaleLine {
  PosInventoryProductMatch? match;

  /// Index into the product's sellable-unit chain: 0 is [Product.unit]
  /// (the biggest unit prices are quoted per), 1..n are [Product.packUnits]
  /// biggest → smallest. Stock always deducts in smallest-unit milliunits
  /// via [unitFactorMilliunits].
  int? billedUnitIndex = 0;
  final TextEditingController quantity = TextEditingController();
  final TextEditingController price = TextEditingController();
  final FocusNode qtyFocus = FocusNode();

  /// True while [price] still holds the auto-filled catalogue price, so a
  /// unit switch can re-derive the per-unit price without clobbering a
  /// manually negotiated one.
  bool priceIsAuto = false;

  Product? get product => match?.product;
  String? get productId => match?.product.id;
  int get onHandMilliunits => match?.onHandMilliunits ?? 0;

  /// Unit label the quantity/price are quoted per.
  String get billingUnit {
    final p = product;
    if (p == null || billedUnitIndex == null) return '';
    return p.unitLabelAt(billedUnitIndex!.clamp(0, p.unitOptionCount - 1));
  }

  /// Smallest-unit milliunits deducted per 1000 billed milliunits — the
  /// value persisted as `sale_items.unit_factor_milliunits`.
  int get unitFactorMilliunits {
    final p = product;
    if (p == null) return 1000;
    return p.unitFactorMilliunitsAt(
      (billedUnitIndex ?? 0).clamp(0, p.unitOptionCount - 1),
    );
  }

  /// Price per billed unit: the unit's configured price when set,
  /// otherwise a proportional share of the biggest-unit catalogue price.
  int priceForUnit() {
    final p = product;
    if (p == null || p.unitOptionCount <= 1) {
      return p?.sellingPriceMinorUnits ?? 0;
    }
    return p.priceForUnitIndex((billedUnitIndex ?? 0).clamp(0, p.unitOptionCount - 1));
  }

  /// Converts a billed quantity into base-unit milliunits — the same
  /// rounding every deduction path applies.
  int stockMilliunitsFor(int billedMilliunits) {
    final factor = unitFactorMilliunits;
    if (factor <= 0 || factor == 1000) return billedMilliunits;
    return (billedMilliunits * factor + 500) ~/ 1000;
  }

  void dispose() {
    quantity.dispose();
    price.dispose();
    qtyFocus.dispose();
  }
}

/// swap checkout context: everything [SalesScreen] needs to replace
/// the waiting remainder of an earlier collect-later sale atomically.
class SaleSwapRequest {
  /// The waiting collect-later sale being swapped out of.
  final String saleId;

  /// sale_item_id → quantity to cancel, in each line's SMALLEST unit
  /// (milliunits) — the same unit the pickups ledger stores.
  final Map<String, int> cancelMilliunits;

  /// The refund the cancellation returns — pre-fills the CASH tender.
  final int refundMinor;

  /// The customer the replacement must stay booked against.
  final String customerId;
  final String customerName;

  final PickupRepository pickups;

  const SaleSwapRequest({
    required this.saleId,
    required this.cancelMilliunits,
    required this.refundMinor,
    required this.customerId,
    required this.customerName,
    required this.pickups,
  });
}

/// One validated line ready to post.
class _ReviewLine {
  final _SaleLine row;
  final int quantityMilliunits;
  final int unitPriceMinorUnits;
  final int discountMinorUnits;
  final int totalMinorUnits;

  const _ReviewLine({
    required this.row,
    required this.quantityMilliunits,
    required this.unitPriceMinorUnits,
    this.discountMinorUnits = 0,
    required this.totalMinorUnits,
  });
}

class SalesScreenState extends State<SalesScreen> {
  static const _uuid = Uuid();

  /// The id this draft is posted under, kept across retries (WEB-01).
  String _draftSaleId = _uuid.v4();

  /// The receipt number fetched for this draft's first post attempt.
  String? _draftReceiptNumber;

  bool _loading = true;
  String? _loadError;
  List<PosSellableStore> _stores = const [];

  /// The store every line sells from. Required before any sale can post.
  PosSellableStore? _store;

  final List<_SaleLine> _lines = [];
  final FocusNode _searchFocus = FocusNode();

  /// Display-only mirror of the computed "On loan" amount.
  final TextEditingController _creditDisplay = TextEditingController();
  final _reasonController = TextEditingController();
  final _cashController = TextEditingController();
  final _bankController = TextEditingController();
  final _bankChoice = BankChoice();

  /// When on, each line gets a "Take now" quantity and the sale is saved
  /// collect_later with the remainder waiting in sale_pickups.
  bool _collectLater = false;
  final List<TextEditingController> _takeNowControllers = [];

  /// The directory customer every sale is booked against. Required on
  /// every sale — walk-in sales use the seeded [walkInCustomerId] record.
  PosCustomer? _creditCustomer;
  List<PosCustomer> _creditCustomers = const [];

  bool get _isTab => widget.swap == null;

  Future<void> refresh() async {
    await Future.wait([
      if (_isTab) _openShift(),
      _loadStores(selectFallback: true),
      _loadCreditCustomers(),
    ]);
  }

  bool get _hasItem => _lines.any((l) => l.match != null);

  /// The POS tab only: a customer or store chosen without an item is dropped
  /// when the user goes to another tab or page. A sale with an item stays.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final shown = Visibility.of(context) && TickerMode.valuesOf(context).enabled;
    if (shown || !_isTab) return;
    // After this frame: the fields are still being built now.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_busy && !_hasItem) _startOver();
    });
  }

  void _startOver() {
    _resetDraft();
    setState(() {
      _store = null;
      _changeTop = false;
    });
  }

  /// ↻ empties the sale. False when the user keeps the items in it.
  Future<bool> _emptyForRefresh() async {
    if (_hasItem) {
      final ok = await confirmAction(
        context,
        title: 'Start this sale again?',
        message: 'The customer, store and items in it are removed.',
        confirmLabel: 'Refresh',
        danger: true,
      );
      if (!ok || !mounted) return false;
    }
    _startOver();
    return true;
  }

  /// Checkout step: 0 = store + items + customer, 1 = payment.
  int _step = 0;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final swap = widget.swap;
    if (swap != null) {
      // A swap replacement is always collect-later and its CASH tender
      // starts at the refund being swapped out.
      _collectLater = true;
      _cashController.text = MoneyUtils.minorUnitsToString(swap.refundMinor);
    }
    if (_isTab) _openShift();
    _loadStores();
    _loadCreditCustomers();
  }

  /// The drawer is always open, so a sale can always be saved.
  Future<void> _openShift() async {
    try {
      await widget.shiftRepository.ensureActiveShift(
        widget.currentUser.id,
        userId: widget.currentUser.id,
      );
    } catch (_) {
      // A missing shift is reported when the sale is saved.
    }
  }

  /// The directory row every anonymous sale falls back to. Seeded on
  /// first load so a till with an empty directory still has a default.
  static const String walkInCustomerId = 'walk-in';
  static const String walkInCustomerName = 'Berari';

  Future<void> _loadCreditCustomers() async {
    final credit = widget.creditRepository;
    if (credit == null) return;
    try {
      var customers = await credit.listCustomers();
      if (!customers.any((c) => c.id == walkInCustomerId)) {
        try {
          await credit.saveCustomer(
            PosCustomer(
              id: walkInCustomerId,
              name: walkInCustomerName,
              createdAt: DateTime.now(),
            ),
          );
          customers = await credit.listCustomers();
        } catch (_) {
          // Directory read-only (e.g. offline cloud edge): keep the list
          // we have; the picker can still create customers at post time.
        }
      }
      if (!mounted) return;
      setState(() {
        customers.sort((a, b) {
          int rank(String id) => id == 'walk-in' ? 0 : id == 'giveaway' ? 1 : 2;
          return rank(a.id).compareTo(rank(b.id));
        });
        _creditCustomers = customers;
        final swap = widget.swap;
        if (swap != null) {
          // A swap keeps the original sale's customer — locked, not picked.
          final matches = customers.where((c) => c.id == swap.customerId);
          _creditCustomer = matches.isEmpty
              ? PosCustomer(
                  id: swap.customerId,
                  name: swap.customerName,
                  createdAt: _epochDate,
                )
              : matches.first;
        }
      });
    } catch (_) {
      // The picker shows an empty list; posting stays disabled because
      // no customer can be selected.
    }
  }

  static final DateTime _epochDate = DateTime.utc(1970);

  @override
  void dispose() {
    for (final line in _lines) {
      line.dispose();
    }
    _reasonController.dispose();
    _searchFocus.dispose();
    _creditDisplay.dispose();
    _cashController.dispose();
    _bankController.dispose();
    _bankChoice.dispose();
    for (final controller in _takeNowControllers) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _loadStores({bool selectFallback = false}) async {
    try {
      final stores =
          await widget.inventoryRepository?.getSellableStores() ?? const [];
      if (!mounted) return;
      setState(() {
        _stores = stores;
        _loadError = null;
        if (selectFallback && _store != null) {
          final matches = stores.where((s) => s.id == _store!.id);
          if (matches.isNotEmpty) {
            _store = matches.first;
          } else if (_lines.isEmpty) {
            _store = stores.isEmpty ? null : stores.first;
          }
        }
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        if (_stores.isEmpty) _loadError = friendlyError(e);
        _loading = false;
      });
    }
  }

  /// A different store means different stock AND possibly different
  /// catalogue availability: every picked line is dropped back to empty so
  /// no line can silently sell another store's product or quantity.
  void _onStorePicked(PosSellableStore store) {
    final dropped = List<_SaleLine>.of(_lines);
    setState(() {
      _store = store;
      _lines.clear();
    });
    for (final line in dropped) {
      line.dispose();
    }
  }

  /// Empties the cart for the next sale: new draft id and receipt, Walk-in
  /// customer, cleared tenders and note, back to step one.
  void _resetDraft() {
    final dropped = List<_SaleLine>.of(_lines);
    setState(() {
      _lines.clear();
      _step = 0;
      _busy = false;
      _collectLater = false;
      _draftSaleId = _uuid.v4();
      _draftReceiptNumber = null;
      _reasonController.clear();
      _cashController.clear();
      _bankController.clear();
      _bankChoice.reset();
      _creditCustomer = null;
    });
    for (final line in dropped) {
      line.dispose();
    }
    for (final c in _takeNowControllers) {
      c.dispose();
    }
    _takeNowControllers.clear();
  }

  // ------------------------------------------------------------------
  // Validation — mirrors what SaleRepository.saveSale enforces, checked up
  // front so the Post button never enables a doomed write.
  // ------------------------------------------------------------------

  ({List<_ReviewLine> lines, String? invalidReason}) get _review {
    final lines = <_ReviewLine>[];
    String? invalidReason;
    // Same product picked on two rows must not oversell the store between
    // them: quantities are summed per product before comparing to stock.
    final requestedByProduct = <String, int>{};
    for (final row in _lines) {
      final touched =
          row.match != null ||
          row.quantity.text.trim().isNotEmpty ||
          row.price.text.trim().isNotEmpty;
      if (!touched) continue;
      void fail(String reason) => invalidReason ??= reason;
      final match = row.match;
      if (match == null) {
        fail('Select a product on every row.');
        continue;
      }
      if (row.billedUnitIndex == null) {
        fail('Pick the unit of ${match.product.name} to go on.');
        continue;
      }
      final qty = MoneyUtils.stringToMilliunits(row.quantity.text.trim());
      if (qty == null || qty <= 0) {
        fail('Enter a quantity for ${match.product.name}.');
        continue;
      }
      final price = _isGiveaway ? 0 : MoneyUtils.stringToMinorUnits(row.price.text.trim());
      if (price == null || (price <= 0 && !_isGiveaway)) {
        fail('Enter a valid unit price.');
        continue;
      }
      final total = MoneyUtils.tryLineTotalMinorUnits(price, qty);
      if (total == null) {
        fail('A line total is too large.');
        continue;
      }
      requestedByProduct[match.product.id] =
          (requestedByProduct[match.product.id] ?? 0) +
          row.stockMilliunitsFor(qty);
      lines.add(
        _ReviewLine(
          row: row,
          quantityMilliunits: qty,
          unitPriceMinorUnits: price,
          totalMinorUnits: total,
        ),
      );
    }
    if (lines.isEmpty && invalidReason == null) {
      invalidReason = 'Add at least one item.';
    }
    if (invalidReason == null && _creditCustomer == null) {
      invalidReason = 'Choose a customer.';
    }
    if (invalidReason == null) {
      for (final line in lines) {
        final requested = requestedByProduct[line.row.productId] ?? 0;
        final available = line.row.onHandMilliunits;
        if (requested > available) {
          final product = line.row.match!.product;
          invalidReason =
              'Not enough ${product.name} '
              'in ${_store?.name ?? 'the selected store'}: '
              '${product.formatStockBreakdown(available)} available, '
              '${product.formatStockBreakdown(requested)} requested.';
          break;
        }
      }
    }
    if (_isGiveaway && invalidReason == null) {
      return (lines: _paidGiveaway(lines), invalidReason: null);
    }
    return (lines: lines, invalidReason: invalidReason);
  }

  /// Home/Giveaway goods are free; money paid on top is spread over them.
  List<_ReviewLine> _paidGiveaway(List<_ReviewLine> lines) {
    final paid = (_cashTender ?? 0) + (_bankTender ?? 0);
    if (paid == 0) return lines;
    final shares = GiveawayMath.spread(paid, [
      for (final l in lines)
        (
          quantityMilliunits: l.quantityMilliunits,
          normalMinor: _normalValue(l),
        ),
    ]);
    return [
      for (final (i, l) in lines.indexed)
        _ReviewLine(
          row: l.row,
          quantityMilliunits: l.quantityMilliunits,
          unitPriceMinorUnits: shares[i].unitPrice,
          discountMinorUnits: shares[i].discount,
          totalMinorUnits: shares[i].total,
        ),
    ];
  }

  int _normalValue(_ReviewLine line) =>
      MoneyUtils.tryLineTotalMinorUnits(
        MoneyUtils.stringToMinorUnits(line.row.price.text) ?? 0,
        line.quantityMilliunits,
      ) ??
      0;

  bool get _bankMissing => (_bankTender ?? 0) > 0 && _bankChoice.missing;

  int get _grandTotal {
    var sum = 0;
    for (final l in _review.lines) {
      sum += l.totalMinorUnits;
    }
    return sum;
  }

  /// Cash tendered, in minor units. Empty field = nothing tendered.
  int? get _cashTender {
    final text = _cashController.text.trim();
    if (text.isEmpty) return 0;
    return MoneyUtils.stringToMinorUnits(text);
  }

  /// Bank amount transferred, in minor units. Empty field = nothing sent.
  int? get _bankTender {
    final text = _bankController.text.trim();
    if (text.isEmpty) return 0;
    return MoneyUtils.stringToMinorUnits(text);
  }

  /// An auto-picklist store always sells collect-later — the warehouse
  /// picks first and ticking the picklist records the PICKUP, so nothing is
  /// taken at the counter.

  /// The loan remainder: total minus cash minus bank. Null when the tenders
  /// overpay the bill or a field does not parse. A swap replacement may
  /// over-tender on purpose — the excess goes back to the customer out of
  /// the same refund — so there the remainder clamps to 0 and the give-back
  /// shows separately.
  int? get _loanRemainder {
    final cash = _cashTender;
    final bank = _bankTender;
    if (cash == null || bank == null) return null;
    final loan = _grandTotal - cash - bank;
    return loan < 0 ? 0 : loan;
  }

  /// Swap give-back: tendered cash+bank beyond the replacement total, in
  /// minor units. Always 0 outside swap mode.
  int get _giveBack {
    final collected = (_cashTender ?? 0) + (_bankTender ?? 0);
    final diff = collected - _grandTotal;
    return diff > 0 ? diff : 0;
  }

  /// Step 0 → 1 gate: a store, a valid cart and a directory customer must
  /// all be in place before the cashier reaches the payment step.
  bool get _canNext {
    final r = _review;
    return !_busy &&
        !_loading &&
        _loadError == null &&
        _store != null &&
        _creditCustomer != null &&
        r.invalidReason == null &&
        r.lines.isNotEmpty;
  }

  /// Take-now is entered in the line's billing unit, 0..line quantity.
  /// An empty field means nothing is taken now (round-3 bug fix: it used
  /// to mean the full line).
  int? _takeNowMilliunits(int index) {
    if (index >= _review.lines.length || index >= _takeNowControllers.length) {
      return 0;
    }
    final text = _takeNowControllers[index].text.trim();
    if (text.isEmpty) return 0;
    return MoneyUtils.stringToMilliunits(text);
  }

  /// True when the walk-in customer (Berari) is selected: Berari pays in
  /// full, never on loan.
  bool get _isBerari => _creditCustomer?.id == walkInCustomerId;
  bool get _isGiveaway => _creditCustomer?.id == 'giveaway';

  /// A credit remainder must land on a saved customer, never Walk-in.
  bool get _loanNeedsCustomer {
    final loan = _loanRemainder ?? 0;
    if (loan <= 0 || widget.swap != null) return false;
    final customer = _creditCustomer;
    return customer == null || customer.id == walkInCustomerId || customer.id == 'giveaway';
  }

  bool get _takeNowValid {
    if (!_collectLater) return true;
    for (var i = 0; i < _review.lines.length; i++) {
      final take = _takeNowMilliunits(i);
      final lineQty = _review.lines[i].quantityMilliunits;
      if (take == null || take < 0 || take > lineQty) return false;
    }
    return true;
  }

  /// Take-now starts at 0 for a swap replacement (the customer is trading
  /// the waiting remainder, not collecting it now) and for an auto-picklist
  /// store (the warehouse has not picked yet); otherwise the full line.
  /// Take-now always starts at 0 (owner's rule: never prefilled).
  int _takeNowDefault(int index) => 0;

  void _syncTakeNowControllers({bool reset = false}) {
    if (reset) {
      for (final c in _takeNowControllers) {
        c.text = '0';
      }
    }
    while (_takeNowControllers.length < _review.lines.length) {
      final index = _takeNowControllers.length;
      _takeNowControllers.add(
        TextEditingController(
          text: MoneyUtils.milliunitsToString(_takeNowDefault(index)),
        ),
      );
    }
    if (_takeNowControllers.length > _review.lines.length) {
      _takeNowControllers
          .sublist(_review.lines.length)
          .map((c) => c.dispose())
          .toList();
      _takeNowControllers.removeRange(
        _review.lines.length,
        _takeNowControllers.length,
      );
    }
  }

  void _enterPaymentStep() {
    _syncTakeNowControllers();
    setState(() => _step = 1);
  }

  /// The note is optional (round-3 rule): it never blocks the sale.
  bool get _canPost {
    return _canNext &&
        (!_isGiveaway || _reasonController.text.trim().isNotEmpty) &&
        _loanRemainder != null &&
        !_loanNeedsCustomer &&
        !_bankMissing &&
        _takeNowValid &&
        // Give-back is cash; the bank tender alone can never exceed the
        // total.
        (_bankTender ?? 0) <= _grandTotal &&
        // Berari pays in full: cash + bank must cover the total (change
        // is allowed, exactly as for other customers).
        (!_isBerari || (_cashTender ?? 0) + (_bankTender ?? 0) >= _grandTotal);
  }

  Future<void> _post() async {
    if (!_canPost) return;
    final review = _review;
    final canCosts = canSeeCosts(widget.currentUser);
    final belowCost = <String>[];
    if (!_isGiveaway) {
      for (final line in review.lines) {
        final product = line.row.match!.product;
        final avg = product.avgCostMm;
        if (avg == null) continue;
        final cost = CostMath.priceForUnitMinor(
          avg,
          line.row.unitFactorMilliunits,
        );
        if (line.unitPriceMinorUnits < cost) {
          belowCost.add(
            '${product.name}: price ${formatMoney(line.unitPriceMinorUnits)} '
            'is below cost${canCosts ? ' (${formatMoney(cost)})' : ''}',
          );
        }
      }
    }
    if (belowCost.isNotEmpty) {
      final ok = await confirmAction(
        context,
        title: 'Price below cost',
        message: belowCost.join('\n'),
        confirmLabel: 'Sell anyway',
      );
      if (!ok || !mounted) return;
    }
    final store = _store!;
    final cash = _cashTender!;
    final bank = _bankTender!;
    final loan = _loanRemainder!;
    final reason = _reasonController.text.trim();
    setState(() {
      _busy = true;
    });
    try {
      final shift = await widget.shiftRepository.ensureActiveShift(
        widget.currentUser.id,
        userId: widget.currentUser.id,
      );
      // One id and receipt per draft (WEB-01): a retry after a timeout sends
      // the same sale, which the server answers as a duplicate instead of
      // booking it twice and deducting stock again.
      final receiptNumber = _draftReceiptNumber ??= await widget.saleRepository
          .nextReceiptNumber(userId: widget.currentUser.id);
      final saleId = _draftSaleId;
      final now = DateTime.now();
      final items = <SaleItem>[
        for (var i = 0; i < review.lines.length; i++)
          () {
            final line = review.lines[i];
            final match = line.row.match!;
            final quantityMilliunits = line.quantityMilliunits;
            final takeNow = _collectLater ? _takeNowMilliunits(i) : null;
            final billingUnit = line.row.billingUnit;
            final quantityText = billingUnit.isEmpty
                ? MoneyUtils.milliunitsToString(quantityMilliunits)
                : '${MoneyUtils.milliunitsToString(quantityMilliunits)} '
                      '$billingUnit';
            return SaleItem(
              id: _uuid.v4(),
              saleId: saleId,
              productId: match.product.id,
              stockStoreId: store.id,
              productNameSnapshot: match.product.name,
              unitPriceSnapshotMinorUnits: line.unitPriceMinorUnits,
              quantityText: quantityText,
              billingQuantityMilliunits: quantityMilliunits,
              unitFactorMilliunits: line.row.unitFactorMilliunits,
              takeNowBillingMilliunits: takeNow,
              lineDiscountMinorUnits: line.discountMinorUnits,
              lineTotalMinorUnits: line.totalMinorUnits,
              // The reason/reference rides on the first line's notes — the
              // same audit channel the old single-line flow used — so it
              // syncs end to end without a schema change.
              notes: i == 0 && reason.isNotEmpty ? reason : null,
            );
          }(),
      ];
      final total = _grandTotal;
      final giveBack = _giveBack;
      // Payment rows always allocate exactly the total. A swap give-back
      // tenders more than the replacement costs, so the cash allocation is
      // capped at what the total still needs and the header records the
      // tendered amount plus the change — the same contract a plain CASH
      // sale uses.
      // _canPost guarantees bank <= total whenever giveBack > 0.
      final cashPay = giveBack > 0 ? total - bank : cash;
      final bankPay = bank;
      final loanPay = giveBack > 0 ? 0 : loan;
      final salePayments = <SalePayment>[
        if (cashPay > 0)
          SalePayment(
            id: _uuid.v4(),
            saleId: saleId,
            method: 'CASH',
            amountMinorUnits: cashPay,
            createdAt: now,
          ),
        if (bankPay > 0)
          SalePayment(
            id: _uuid.v4(),
            saleId: saleId,
            method: 'BANK',
            amountMinorUnits: bankPay,
            bankName: _bankChoice.name,
            createdAt: now,
          ),
        if (loanPay > 0)
          SalePayment(
            id: _uuid.v4(),
            saleId: saleId,
            method: 'LOAN',
            amountMinorUnits: loanPay,
            createdAt: now,
          ),
      ];
      final method = salePayments.isEmpty
          ? 'CASH'
          : deriveSalePaymentMethod(salePayments);
      final swapReq = widget.swap;
      final sale = Sale(
        id: saleId,
        receiptNumber: receiptNumber,
        cashierId: widget.currentUser.id,
        deviceId: widget.deviceId,
        shiftId: shift.id,
        // A swap keeps the original sale's customer verbatim — the repo
        // refuses a replacement booked against anybody else.
        customerName: swapReq?.customerName ?? _creditCustomer?.name ?? '',
        customerId: swapReq?.customerId ?? _creditCustomer?.id,
        paymentMethod: method,
        collectLater: _collectLater,
        subtotalMinorUnits: total,
        discountMinorUnits: 0,
        totalMinorUnits: total,
        // Header contract: MIXED records the collected cash+bank with no
        // change; CASH records the tendered amount with the give-back as
        // change; every other method settles for the full total.
        amountPaidMinorUnits: method == 'MIXED'
            ? cashPay + bankPay
            : method == 'CASH' && giveBack > 0
            ? cash + bank
            : total,
        changeMinorUnits: method == 'CASH' && giveBack > 0 ? giveBack : 0,
        createdAt: now,
        items: items,
        payments: salePayments,
      );
      if (swapReq != null) {
        await swapReq.pickups.swap(
          saleId: swapReq.saleId,
          cancelMilliunits: swapReq.cancelMilliunits,
          newSale: sale,
          userId: widget.currentUser.id,
        );
      } else {
        await widget.saleRepository.saveSale(sale);
      }
      widget.onSaleCompleted?.call();
      await _finish(
        receiptNumber,
        title: swapReq != null ? 'Items swapped' : 'Sale completed',
        detail: '$receiptNumber · ${MoneyUtils.formatBr(total)}',
      );
    } on CloudInventoryConflictException {
      // The sale committed but its deduction needs owner review — same
      // contract the old flow had: refresh data, do not offer a retry.
      widget.onSaleCompleted?.call();
      await _finish(
        'recorded',
        title: 'Sale recorded',
        detail:
            'The stock deduction needs owner review. Do not enter this sale '
            'again.',
        notice:
            'The sale was recorded, but its stock deduction needs owner '
            'review. Do not enter this sale again.',
      );
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        await showResult(
          context,
          ok: false,
          title: 'Sale not completed',
          detail: friendlyError(e),
        );
      }
    }
  }

  /// ✓ card, then reset the cart (POS tab) or pop with the receipt.
  Future<void> _finish(
    String receiptNumber, {
    required String title,
    required String detail,
    String? notice,
  }) async {
    if (!mounted) return;
    await showResult(context, ok: true, title: title, detail: detail);
    if (!mounted) return;
    if (_isTab) {
      _resetDraft();
    } else {
      Navigator.of(context).pop((receiptNumber, notice));
    }
  }

  // ------------------------------------------------------------------
  // Build
  // ------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Step two is a sub-step of the same screen; system back must return
      // to step one rather than popping the route and losing the cart.
      canPop: (_step == 0 && !_isTab) || _busy,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_step == 1) setState(() => _step = 0);
      },
      child: Scaffold(
        backgroundColor: AppDesign.screenBg,
        appBar: _topBar(),
        body: AppBackground(child: _body()),
      ),
    );
  }

  PreferredSizeWidget _topBar() {
    if (_step == 1) {
      final store = _store;
      final customer = widget.swap?.customerName ?? _creditCustomer?.name;
      return AppTopBar(
        title: 'Payment',
        onBack: () {
          if (_busy) return;
          setState(() => _step = 0);
        },
        subtitle: [
          ?customer,
          if (store != null) 'from ${store.name}',
        ].join(', '),
        actions: [
          if (!isPhone(context) && (customer != null || store != null))
            Text(
              [?customer, if (store != null) 'from ${store.name}'].join(' · '),
              style: TextStyle(
                color: AppDesign.textMuted,
                fontSize: 12.5,
                fontFamily: AppDesign.fontBody,
              ),
            ),
        ],
      );
    }
    return AppTopBar(
      title: widget.swap != null ? 'Swap items' : 'New sale',
      showBack: !_isTab,
      onBack: _isTab
          ? null
          : () {
              if (_busy) return;
              Navigator.of(context).maybePop();
            },
      actions: [
        if (!isPhone(context))
          TopBarPill(
            icon: CupertinoIcons.calendar,
            label: formatDayShort(DateTime.now()),
          ),
        if (_isTab) RefreshButton(before: _emptyForRefresh, onRefresh: refresh),
        MoreMenu(
          items: [
            if (widget.onOpenSalesHistory != null)
              MoreMenuItem(
                label: 'Sales history',
                onTap: widget.onOpenSalesHistory,
              ),
            if (widget.onOpenPickups != null)
              MoreMenuItem(label: 'ቀሪ እቃ', onTap: widget.onOpenPickups),
            MoreMenuItem(
              label: 'Clear sale',
              danger: true,
              enabled: _lines.isNotEmpty && widget.swap == null,
              onTap: _confirmClear,
            ),
          ],
        ),
      ],
    );
  }

  Widget _body() {
    if (_loading) {
      return const Center(child: CupertinoActivityIndicator());
    }
    if (_loadError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _loadError!,
                textAlign: TextAlign.center,
                style: TextStyle(color: AppDesign.amountRed, fontSize: 13),
              ),
              const SizedBox(height: 12),
              TextButton(
                onPressed: () {
                  setState(() {
                    _loading = true;
                    _loadError = null;
                  });
                  _loadStores();
                },
                child: const Text('Retry'),
              ),
            ],
          ),
        ),
      );
    }
    if (_stores.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'No store sells from POS yet',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppDesign.textMuted, fontSize: 14),
          ),
        ),
      );
    }
    final review = _review;
    return _step == 0 ? _cartStep(review) : _paymentStep(review);
  }

  /// Phone: the customer and store are one line until "Change" is pressed.
  bool _changeTop = false;

  // -- Step 1: cart ----------------------------------------------------

  Widget _cartStep(({List<_ReviewLine> lines, String? invalidReason}) review) {
    final count = _lines.where((l) => l.match != null).length;
    final showReason = _lines.isNotEmpty && review.invalidReason != null
        ? review.invalidReason
        : null;
    return EditorLayout(
      main: [
        _topCard(),
        _itemsCard(),
        // Phone users do not get the side summary card, so the reason the
        // cart cannot advance must live in the main column too.
        if (showReason != null)
          Text(
            showReason,
            style: TextStyle(
              color: AppDesign.amountAmber,
              fontSize: 12,
              fontFamily: AppDesign.fontBody,
            ),
          ),
      ],
      side: [
        KitCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SummaryRow('Items', '$count'),
              SummaryRow('Items total', formatMoney(_grandTotal), bold: true),
              const KitDivider(),
              SummaryRow(
                'Total',
                MoneyUtils.formatBr(_grandTotal),
                big: true,
                tone: SummaryTone.green,
              ),
              if (showReason != null) ...[
                const SizedBox(height: 6),
                Text(
                  showReason,
                  style: TextStyle(
                    color: AppDesign.amountAmber,
                    fontSize: 12,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ],
            ],
          ),
        ),
        BusyButton(
          key: const Key('pos_next_payment'),
          label: 'Next: payment',
          big: true,
          onPressed: _canNext ? () async => _enterPaymentStep() : null,
        ),
        if (widget.swap == null)
          BusyButton(
            label: 'Clear sale',
            style: BusyButtonStyle.outline,
            onPressed: _lines.isEmpty ? null : _confirmClear,
          ),
      ],
      bottomBar: EditorBottomBar(
        caption: '$count ${count == 1 ? 'item' : 'items'}',
        value: MoneyUtils.formatBr(_grandTotal),
        button: BusyButton(
          label: 'Next: payment',
          onPressed: _canNext ? () async => _enterPaymentStep() : null,
        ),
      ),
    );
  }

  Future<void> _confirmClear() async {
    if (_lines.isEmpty) return;
    final ok = await confirmAction(
      context,
      title: 'Clear this sale?',
      confirmLabel: 'Clear sale',
      danger: true,
    );
    if (!ok || !mounted) return;
    _resetDraft();
  }

  Widget _topCard() {
    final store = _store;
    final customerField = CustomerTypeAhead(
      // A new sale also forgets a half-typed name.
      key: ValueKey(_draftSaleId),
      credit: widget.creditRepository,
      customers: _creditCustomers,
      selected: _creditCustomer,
      hint: 'Choose customer',
      locked: widget.swap != null || widget.creditRepository == null,
      onChanged: (c) => setState(() {
        final wasGiveaway = _creditCustomer?.id == 'giveaway';
        _creditCustomer = c;
        _changeTop = false;
        if (c.id == 'giveaway') {
          _collectLater = false;
        }
        if (wasGiveaway != (c.id == 'giveaway')) {
          _cashController.clear();
          _bankController.clear();
        }
      }),
      onCreated: (c) => setState(() {
        if (!_creditCustomers.any((x) => x.id == c.id)) {
          _creditCustomers = [..._creditCustomers, c];
        }
      }),
    );
    final storeField = KitSelect<String>(
      key: const Key('pos_store_select'),
      value: store?.id,
      hint: 'Choose store',
      height: 46,
      options: [for (final s in _stores) KitOption(s.id, s.name)],
      onChanged: _busy || widget.swap != null && _lines.isNotEmpty
          ? null
          : (id) async {
              if (id == _store?.id) return;
              if (_lines.isNotEmpty) {
                final ok = await confirmAction(
                  context,
                  title: 'Change the store?',
                  message: 'The items in this sale will be removed.',
                  confirmLabel: 'Change store',
                );
                if (!ok || !mounted) return;
              }
              _changeTop = false;
              _onStorePicked(_stores.firstWhere((s) => s.id == id));
            },
    );
    final customer = widget.swap?.customerName ?? _creditCustomer?.name;
    if (isPhone(context) && !_changeTop && customer != null && store != null) {
      return PhoneBand(
        child: PhoneRow(
          customer,
          key: const Key('pos_top_line'),
          sub: 'Selling from ${store.name}',
          leading: Icon(
            CupertinoIcons.person,
            size: 20,
            color: AppDesign.textSecondary,
          ),
          trailing: TextButton(
            onPressed: () => setState(() => _changeTop = true),
            child: const Text('Change'),
          ),
        ),
      );
    }
    return KitCard(
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 520) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const KitLabel('Customer'),
                customerField,
                const SizedBox(height: 12),
                const KitLabel('Selling store'),
                storeField,
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 3,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [const KitLabel('Customer'), customerField],
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                flex: 2,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [const KitLabel('Selling store'), storeField],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<List<ItemSearchResult<PosInventoryProductMatch>>> _searchItems(
    String query,
  ) async {
    final store = _store;
    if (store == null) return const [];
    final matches = await widget.inventoryRepository!.searchProducts(
      storeId: store.id,
      query: query,
      limit: 30,
    );
    return [
      for (final m in matches)
        ItemSearchResult(
          value: m,
          title: m.product.name,
          subtitle:
              '${m.product.code} · '
              '${m.product.formatStockBreakdown(m.onHandMilliunits)} '
              'in ${store.name}',
          trailing: formatMoney(m.product.priceForUnitIndex(0)),
        ),
    ];
  }

  /// Search pick: a product already in the table gets +1 on its row,
  /// otherwise a new row with qty 1 and the catalogue price for the
  /// biggest unit; focus moves to that row's Qty cell.
  void _addProduct(PosInventoryProductMatch match) {
    final int? unitIndex = match.product.unitOptionCount == 1 ? 0 : null;
    final line = _SaleLine()
      ..match = match
      ..billedUnitIndex = unitIndex
      ..priceIsAuto = true;
    line.quantity.text = '';
    line.price.text = unitIndex == null ? '' : MoneyUtils.minorUnitsToString(line.priceForUnit());
    setState(() {
      _lines.add(line);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) line.qtyFocus.requestFocus();
    });
  }

  int? _rowTotal(_SaleLine row) {
    final match = row.match;
    if (match == null) return null;
    final qty = MoneyUtils.stringToMilliunits(row.quantity.text.trim());
    final price = MoneyUtils.stringToMinorUnits(row.price.text.trim());
    if (qty == null || qty <= 0 || price == null || price <= 0) return null;
    return MoneyUtils.tryLineTotalMinorUnits(price, qty);
  }

  void _removeLine(_SaleLine line) {
    setState(() {
      _lines.remove(line);
    });
    line.dispose();
  }

  void _setUnit(_SaleLine row, int index) {
    setState(() {
      row.billedUnitIndex = index;
      if (row.priceIsAuto) {
        row.price.text = MoneyUtils.minorUnitsToString(row.priceForUnit());
      }
    });
  }

  Widget _unitSelect(_SaleLine row) {
    final product = row.product!;
    return KitSelect<int>(
      value: row.billedUnitIndex,
      hint: 'Pick unit',
      options: [
        for (var i = 0; i < product.unitOptionCount; i++)
          KitOption(
            i,
            product.unitLabelAt(i),
            sub: formatMoney(product.priceForUnitIndex(i)),
          ),
      ],
      onChanged: product.unitOptionCount <= 1 ? null : (i) => _setUnit(row, i),
    );
  }

  bool _rowOverStock(_SaleLine row) {
    final product = row.product;
    if (product == null) return false;
    var requested = 0;
    for (final r in _lines) {
      if (r.match == null || r.match!.product.id != product.id) continue;
      final qty = MoneyUtils.stringToMilliunits(r.quantity.text.trim());
      if (qty == null || qty <= 0) continue;
      requested += r.stockMilliunitsFor(qty);
    }
    return requested > row.onHandMilliunits;
  }

  String _stockLine(_SaleLine row) {
    final product = row.product!;
    if (_rowOverStock(row)) {
      return 'Only ${product.formatStockBreakdown(row.onHandMilliunits)} '
          'in ${_store?.name ?? ''}';
    }
    return '${product.formatStockBreakdown(row.onHandMilliunits)} '
        'in ${_store?.name ?? ''}';
  }

  Widget _itemsCard() {
    final store = _store;
    final search = ItemSearchRow<PosInventoryProductMatch>(
      key: ValueKey('pos_search_${store?.id}'),
      focusNode: _searchFocus,
      enabled: store != null,
      disabledHint: 'Choose a store first.',
      search: _searchItems,
      onPicked: _addProduct,
    );
    return KitCard(
      padding: EdgeInsets.zero,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final phone = constraints.maxWidth < 640;
          if (phone) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (isPhone(context)) ...[
                  Padding(padding: const EdgeInsets.all(12), child: search),
                  for (final row in _lines) _compactLine(row),
                ] else ...[
                  for (var i = 0; i < _lines.length; i++)
                    _phoneLine(i, _lines[i]),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 12,
                    ),
                    child: search,
                  ),
                ],
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                color: AppDesign.headerTint,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                child: const Row(
                  children: [
                    SizedBox(width: 34, child: KitHeadCell('No.')),
                    Expanded(flex: 5, child: KitHeadCell('Item')),
                    SizedBox(width: 8),
                    SizedBox(width: 118, child: KitHeadCell('Unit')),
                    SizedBox(width: 8),
                    SizedBox(
                      width: 90,
                      child: KitHeadCell('Qty', align: TextAlign.right),
                    ),
                    SizedBox(width: 8),
                    SizedBox(
                      width: 120,
                      child: KitHeadCell('Unit price', align: TextAlign.right),
                    ),
                    SizedBox(width: 8),
                    Expanded(
                      flex: 3,
                      child: KitHeadCell('Total', align: TextAlign.right),
                    ),
                    SizedBox(width: 42),
                  ],
                ),
              ),
              for (var i = 0; i < _lines.length; i++) _tableLine(i, _lines[i]),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                child: Row(
                  children: [
                    SizedBox(
                      width: 34,
                      child: Text(
                        '${_lines.length + 1}',
                        style: TextStyle(
                          color: AppDesign.textMuted,
                          fontSize: 13,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    ),
                    Expanded(child: search),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _qtyField(_SaleLine row) => KitTextField(
    controller: row.quantity,
    focusNode: row.qtyFocus,
    numeric: true,
    alignRight: true,
    hint: '0',
    onChanged: (_) => setState(() {}),
    onSubmitted: (_) => _searchFocus.requestFocus(),
  );

  Widget _priceField(_SaleLine row) => KitTextField(
    controller: row.price,
    hint: '–',
    enabled: row.billedUnitIndex != null,
    numeric: true,
    alignRight: true,
    onChanged: (_) => setState(() {
      row.priceIsAuto = false;
    }),
    onSubmitted: (_) => _searchFocus.requestFocus(),
  );

  Widget _tableLine(int index, _SaleLine row) {
    final total = _rowTotal(row);
    return Container(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AppDesign.hairline)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          SizedBox(
            width: 34,
            child: Text(
              '${index + 1}',
              style: TextStyle(
                color: AppDesign.textStrong,
                fontSize: 13,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ),
          Expanded(
            flex: 5,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  row.product?.name ?? '',
                  softWrap: true,
                  style: TextStyle(
                    color: AppDesign.textStrong,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
                Text(
                  _stockLine(row),
                  softWrap: true,
                  style: TextStyle(
                    color: _rowOverStock(row)
                        ? AppDesign.amountRed
                        : AppDesign.textMuted,
                    fontSize: 11.5,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
                if (row.billedUnitIndex == null)
                  Text('Pick the unit of ${row.product!.name} to go on.',
                    style: TextStyle(color: AppDesign.amountAmber)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(width: 118, child: _unitSelect(row)),
          const SizedBox(width: 8),
          SizedBox(width: 90, child: _qtyField(row)),
          const SizedBox(width: 8),
          if (!_isGiveaway) SizedBox(width: 120, child: _priceField(row)),
          const SizedBox(width: 8),
          Expanded(
            flex: 3,
            child: Text(
              total == null ? '–' : formatMoney(total),
              textAlign: TextAlign.right,
              style: AppDesign.data(
                fontSize: 13.5,
                weight: FontWeight.w700,
                color: AppDesign.textStrong,
              ),
            ),
          ),
          const SizedBox(width: 10),
          RemoveRowButton(
            tooltip: 'Remove ${row.product?.name ?? 'item'}',
            onTap: _busy ? null : () => _removeLine(row),
          ),
        ],
      ),
    );
  }

  String _moneyText(String text) {
    final minor = MoneyUtils.stringToMinorUnits(text.trim());
    return minor == null ? text : formatMoney(minor);
  }

  /// Phone: one short row per item, changed in a sheet.
  Widget _compactLine(_SaleLine row) {
    final product = row.product!;
    final total = _rowTotal(row);
    final qty = row.quantity.text.trim();
    final noUnit = row.billedUnitIndex == null;
    return DecoratedBox(
      key: ObjectKey(row),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: AppDesign.hairline)),
      ),
      child: PhoneLine(
        name: product.name,
        detail: [
          '${qty.isEmpty ? '0' : qty} ${row.billingUnit}',
          if (!_isGiveaway) '× ${_moneyText(row.price.text)}',
        ].join(' '),
        total: total == null ? '–' : formatMoney(total),
        stock: _stockLine(row),
        warning: noUnit
            ? 'Pick the unit of ${product.name} to go on.'
            : _rowOverStock(row)
            ? _stockLine(row)
            : null,
        color: !noUnit && _rowOverStock(row) ? AppDesign.amountRed : null,
        openNow: qty.isEmpty,
        unit: product.unitOptionCount <= 1 ? null : _unitSelect(row),
        qty: _busy
            ? null
            : QtyStepper(
                controller: row.quantity,
                max: 1 << 40,
                hint: '0',
                fieldWidth: 110,
                autofocus: qty.isEmpty && !noUnit,
                onChanged: (_) => setState(() {}),
              ),
        priceLabel: noUnit ? 'Price' : 'Price for 1 ${row.billingUnit}',
        price: _isGiveaway ? null : _priceField(row),
        onRemove: _busy ? null : () => _removeLine(row),
      ),
    );
  }

  Widget _phoneLine(int index, _SaleLine row) {
    final total = _rowTotal(row);
    return Container(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AppDesign.hairline)),
      ),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${index + 1}. ${row.product?.name ?? ''}',
                      softWrap: true,
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                    Text(
                      _stockLine(row),
                      softWrap: true,
                      style: TextStyle(
                        color: _rowOverStock(row)
                            ? AppDesign.amountRed
                            : AppDesign.textMuted,
                        fontSize: 11.5,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                    if (row.billedUnitIndex == null)
                      Text('Pick the unit of ${row.product!.name} to go on.',
                        style: TextStyle(color: AppDesign.amountAmber)),
                  ],
                ),
              ),
              Text(
                total == null ? '–' : formatMoney(total),
                style: AppDesign.data(
                  fontSize: 14,
                  weight: FontWeight.w700,
                  color: AppDesign.textStrong,
                ),
              ),
              const SizedBox(width: 8),
              RemoveRowButton(
                tooltip: 'Remove ${row.product?.name ?? 'item'}',
                onTap: _busy ? null : () => _removeLine(row),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              QtyStepper(
                controller: row.quantity,
                max: 1 << 40,
                hint: '0',
                onChanged: (_) => setState(() {}),
              ),
              SizedBox(width: 110, child: _unitSelect(row)),
              if (!_isGiveaway) SizedBox(width: 120, child: _priceField(row)),
            ],
          ),
        ],
      ),
    );
  }

  // -- Step 2: payment -------------------------------------------------

  Widget _paymentStep(
    ({List<_ReviewLine> lines, String? invalidReason}) review,
  ) {
    final total = _grandTotal;
    final loan = _loanRemainder ?? 0;
    final collected = ((_cashTender ?? 0) + (_bankTender ?? 0)).clamp(0, total);
    final laterParts = <String>[];
    if (_collectLater) {
      for (var i = 0; i < review.lines.length; i++) {
        final later =
            review.lines[i].quantityMilliunits - (_takeNowMilliunits(i) ?? 0);
        if (later > 0) {
          laterParts.add(
            '${review.lines[i].row.product?.name ?? ''} '
            '${MoneyUtils.milliunitsToString(later)}',
          );
        }
      }
    }
    final blocker = _postBlocker;
    final complete = BusyButton(
      key: const Key('pos_complete_sale'),
      label: 'Complete sale',
      big: true,
      onPressed: _canPost ? _post : null,
    );
    return EditorLayout(
      main: [
        _paidCard(),
        if (!_isGiveaway) _collectLaterCard(review),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            KitLabel(_isGiveaway ? 'Reason (required)' : 'Note (optional)'),
            KitTextField(
              fieldKey: const Key('pos_note'),
              controller: _reasonController,
              hint: _isGiveaway ? 'For example: taken home' : 'Add a note',
              onChanged: (_) => setState(() {}),
            ),
          ],
        ),
      ],
      side: [
        KitCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final line in review.lines)
                SummaryRow(
                  '${line.row.product?.name ?? ''} '
                  '${MoneyUtils.milliunitsToString(line.quantityMilliunits)}'
                  '${_isGiveaway ? '' : ' × ${formatMoney(line.unitPriceMinorUnits)}'}',
                  formatMoney(line.totalMinorUnits),
                ),
              if (_isGiveaway)
                SummaryRow(
                  'Normal price',
                  formatMoney(
                    review.lines.fold(0, (sum, l) => sum + _normalValue(l)),
                  ),
                ),
              const KitDivider(),
              SummaryRow(
                _isGiveaway ? (total > 0 ? 'Paid' : 'To pay') : 'Total',
                MoneyUtils.formatBr(total),
                big: true,
                tone: SummaryTone.green,
              ),
              if (_isGiveaway)
                Text(
                  total > 0
                      ? 'Stock goes down as in a normal sale. The money is '
                            'counted like any payment.'
                      : 'Stock goes down as in a normal sale. No money is counted.',
                  style: TextStyle(color: AppDesign.textMuted, fontSize: 13),
                )
              else
                SummaryRow('Paid', formatMoney(collected)),
              if (loan > 0)
                SummaryRow(
                  'On loan',
                  formatMoney(loan),
                  tone: SummaryTone.amber,
                ),
              if (_giveBack > 0)
                SummaryRow(
                  'Give back',
                  formatMoney(_giveBack),
                  tone: SummaryTone.green,
                ),
              if (laterParts.isNotEmpty)
                SummaryRow(
                  'To ቀሪ እቃ',
                  laterParts.join(' · '),
                  tone: SummaryTone.amber,
                ),
              if (blocker != null) ...[
                const SizedBox(height: 6),
                Text(
                  blocker,
                  style: TextStyle(
                    color: AppDesign.amountAmber,
                    fontSize: 12,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ],
            ],
          ),
        ),
        complete,
      ],
      // The reason the button is off, which the side card shows on a computer.
      phoneSide: [
        if (blocker != null)
          Text(
            blocker,
            style: AppDesign.body(color: AppDesign.amountAmber, fontSize: 13),
          ),
      ],
      bottomBar: EditorBottomBar(
        caption: loan > 0
            ? 'Paid ${formatMoney(collected)}, on loan ${formatMoney(loan)}'
            : 'Total',
        value: MoneyUtils.formatBr(total),
        button: BusyButton(
          label: 'Complete sale',
          onPressed: _canPost ? _post : null,
        ),
      ),
    );
  }

  /// Why Complete sale is disabled, in one plain sentence (null = ready).
  String? get _postBlocker {
    if (_canPost) return null;
    if (_isGiveaway && _reasonController.text.trim().isEmpty) {
      return 'Write the reason to complete the sale.';
    }
    if (_cashTender == null || _bankTender == null) {
      return 'Enter amounts like 1500 or 1500.50.';
    }
    if (_bankMissing) return 'Choose which bank the money went into.';
    if ((_bankTender ?? 0) > _grandTotal) {
      return 'Bank can not be more than the total.';
    }
    if (_isBerari) {
      if ((_cashTender ?? 0) + (_bankTender ?? 0) < _grandTotal) {
        return 'Berari pays in full. Cash + bank must cover '
            '${formatMoney(_grandTotal)}.';
      }
    } else if (_loanNeedsCustomer) {
      return 'Pick a saved customer to leave money on loan.';
    }
    if (!_takeNowValid) return 'Takes now can not be more than bought.';
    return null;
  }

  Widget _paidCard() {
    final loan = _loanRemainder ?? 0;
    _creditDisplay.text = _isBerari ? formatMoney(0) : formatMoney(loan);
    Widget field(String label, Widget child) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [KitLabel(label), child],
    );
    final cash = field(
      'Cash',
      KitTextField(
        fieldKey: const Key('pos_cash'),
        controller: _cashController,
        numeric: true,
        alignRight: true,
        bold: true,
        hint: '0',
        height: 46,
        onChanged: (_) => setState(() {}),
      ),
    );
    final bank = field(
      'Bank',
      KitTextField(
        fieldKey: const Key('pos_bank'),
        controller: _bankController,
        numeric: true,
        alignRight: true,
        bold: true,
        hint: '0',
        height: 46,
        onChanged: (_) => setState(() {}),
      ),
    );
    final credit = field(
      'On loan',
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          KitTextField(
            controller: _creditDisplay,
            readOnly: true,
            alignRight: true,
            bold: true,
            height: 46,
          ),
          if (_isBerari) ...[
            const SizedBox(height: 4),
            Text(
              'Berari pays in full. Cash + bank must cover '
              '${formatMoney(_grandTotal)}.',
              key: const Key('pos_berari_caption'),
              style: TextStyle(
                color: AppDesign.textMuted,
                fontSize: 11.5,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ],
        ],
      ),
    );
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          KitCardTitle(
            _isGiveaway ? 'Paid on top (optional)' : 'How is it paid?',
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.maxWidth < 480) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    cash,
                    const SizedBox(height: 10),
                    bank,
                    if (!_isGiveaway) ...[
                      const SizedBox(height: 10),
                      credit,
                    ],
                  ],
                );
              }
              return Row(
                children: [
                  Expanded(child: cash),
                  const SizedBox(width: 12),
                  Expanded(child: bank),
                  if (!_isGiveaway) ...[
                    const SizedBox(width: 12),
                    Expanded(child: credit),
                  ],
                ],
              );
            },
          ),
          if ((_bankTender ?? 0) > 0) ...[
            const SizedBox(height: 10),
            BankPicker(
              choice: _bankChoice,
              onChanged: () => setState(() {}),
            ),
          ],
          if (!_isGiveaway) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 4,
            children: [
              TextButton(
                key: const Key('pos_all_cash'),
                onPressed: () => setState(() {
                  _cashController.text = MoneyUtils.minorUnitsToString(
                    _grandTotal,
                  );
                  _bankController.text = '';
                }),
                child: const Text('All cash'),
              ),
              TextButton(
                key: const Key('pos_all_bank'),
                onPressed: () => setState(() {
                  _bankController.text = MoneyUtils.minorUnitsToString(
                    _grandTotal,
                  );
                  _cashController.text = '';
                }),
                child: const Text('All bank'),
              ),
            ],
          ),
          ],
          if (_giveBack > 0) ...[
            const SizedBox(height: 10),
            SummaryRow(
              'Give back',
              formatMoney(_giveBack),
              tone: SummaryTone.green,
              bold: true,
            ),
          ],
        ],
      ),
    );
  }

  Widget _collectLaterCard(
    ({List<_ReviewLine> lines, String? invalidReason}) review,
  ) {
    final locked = widget.swap != null;
    final goesTo = (_store?.autoPicklist ?? false)
        ? 'Warehouse list'
        : 'ቀሪ እቃ';
    return KitCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 10, 12, 10),
            child: KitCardTitle(
              'Send to ቀሪ እቃ',
              trailing: Switch(
                key: const Key('pos_collect_later'),
                value: _collectLater,
                activeTrackColor: AppDesign.primary,
                onChanged: locked
                    ? null
                    : (value) => setState(() {
                        _collectLater = value;
                        _syncTakeNowControllers(reset: value);
                      }),
              ),
            ),
          ),
          if (_collectLater) ...[
            if (MediaQuery.sizeOf(context).width >= 620)
            Container(
              color: AppDesign.headerTint,
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 9),
              child: const Row(
                children: [
                  Expanded(flex: 3, child: KitHeadCell('Item')),
                  Expanded(
                    flex: 2,
                    child: KitHeadCell('Bought', align: TextAlign.right),
                  ),
                  SizedBox(width: 16),
                  SizedBox(width: 170, child: KitHeadCell('Takes now')),
                  Expanded(
                    flex: 2,
                    child: KitHeadCell('ቀሪ እቃ', align: TextAlign.right),
                  ),
                  SizedBox(width: 12),
                  SizedBox(width: 118, child: KitHeadCell('Goes to')),
                ],
              ),
            ),
            for (var i = 0; i < review.lines.length; i++)
              _collectRow(i, review.lines[i], goesTo),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 10, 18, 14),
              child: Wrap(
                spacing: 10,
                children: [
                  _smallPill('Send all to ቀሪ እቃ', () => _setAllTakeNow(false)),
                  _smallPill('All now', () => _setAllTakeNow(true)),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _smallPill(String label, VoidCallback onTap) => InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(AppDesign.pillRadius),
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.pillRadius),
        border: Border.all(color: AppDesign.fieldBorder),
        boxShadow: AppDesign.pillShadow,
      ),
      child: Text(
        label,
        style: TextStyle(
          color: AppDesign.textStrong,
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          fontFamily: AppDesign.fontBody,
        ),
      ),
    ),
  );

  void _setAllTakeNow(bool now) {
    final lines = _review.lines;
    setState(() {
      for (var i = 0; i < lines.length && i < _takeNowControllers.length; i++) {
        _takeNowControllers[i].text = MoneyUtils.milliunitsToString(
          now ? lines[i].quantityMilliunits : 0,
        );
      }
    });
  }

  Widget _collectRow(int i, _ReviewLine line, String goesTo) {
    final unit = line.row.billingUnit;
    final take = _takeNowMilliunits(i) ?? 0;
    final later = line.quantityMilliunits - take;
    return Container(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AppDesign.hairline)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final stepper = QtyStepper(
            fieldKey: Key('pos_take_now_$i'),
            controller: _takeNowControllers[i],
            max: line.quantityMilliunits,
            fieldWidth: 64,
            onChanged: (_) => setState(() {}),
          );
          final laterText = Text(
            MoneyUtils.milliunitsToString(later < 0 ? 0 : later),
            textAlign: TextAlign.right,
            style: AppDesign.data(
              fontSize: 13.5,
              weight: FontWeight.w700,
              color: later > 0 ? AppDesign.amountAmber : AppDesign.textMuted,
            ),
          );
          final chip = later > 0
              ? StatusChip(goesTo, tone: StatusTone.blue)
              : const SizedBox.shrink();
          final name = Text(
            line.row.product?.name ?? '',
            softWrap: true,
            style: TextStyle(
              color: AppDesign.textStrong,
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              fontFamily: AppDesign.fontBody,
            ),
          );
          if (constraints.maxWidth < 560) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(child: name),
                    Text(
                      'Bought ${formatQty(line.quantityMilliunits, unit)}',
                      style: TextStyle(
                        color: AppDesign.textSecondary,
                        fontSize: 12.5,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [stepper, const Text('ቀሪ እቃ'), laterText, chip],
                ),
              ],
            );
          }
          return Row(
            children: [
              Expanded(flex: 3, child: name),
              Expanded(
                flex: 2,
                child: Text(
                  formatQty(line.quantityMilliunits, unit),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    color: AppDesign.textStrong,
                    fontSize: 13,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
              const SizedBox(width: 16),
              SizedBox(width: 170, child: stepper),
              Expanded(flex: 2, child: laterText),
              const SizedBox(width: 12),
              SizedBox(
                width: 118,
                child: Align(alignment: Alignment.centerLeft, child: chip),
              ),
            ],
          );
        },
      ),
    );
  }
}
