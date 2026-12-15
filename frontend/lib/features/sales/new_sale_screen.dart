import 'dart:async';
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart'
    show CloudInventoryConflictException;

import '../../core/theme/app_design.dart';
import '../purchasing/purchasing_common.dart';

/// New Sale — the single-screen checkout form behind the POS "+" button.
///
/// One page replaces the old two-dialog flow: the selling store is picked
/// first (required — it is the stock source for every line), then item rows
/// (store-scoped catalogue product / quantity / unit price / live total),
/// customer name, payment method, a reason/reference and the grand total.
/// Posting goes through [SaleRepository.saveSale], which validates, deducts
/// stock and enqueues sync in one transaction. Every line must be an
/// inventory product stocked in the selected store — free-text "manual"
/// lines are no longer accepted for new sales.
///
/// Pops with a `(receiptNumber, notice)` record on success — [notice] is
/// non-null only when the sale committed but its stock deduction needs
/// owner review — and `null` when the cashier cancels.
class NewSaleScreen extends StatefulWidget {
  final SaleRepository saleRepository;
  final ShiftRepository shiftRepository;

  /// Store-scoped catalogue/stock lookup. Required: without it there is no
  /// inventory to sell from, so the form refuses to open a sale.
  final PosInventoryRepository inventoryRepository;

  /// Customer credit directory. A sale with a loan remainder must name a
  /// credit customer so the debt lands on a real account; without the
  /// repository such sales cannot be posted.
  final CreditRepository? creditRepository;
  final String deviceId;
  final User currentUser;

  /// Fired after a successful post so the caller can refresh data screens
  /// and nudge sync.
  final VoidCallback? onDataChanged;

  /// F1 swap mode: set when this checkout replaces the waiting remainder of
  /// an earlier collect-later sale. Posting calls
  /// [SaleSwapRequest.pickups].swap instead of
  /// [SaleRepository.saveSale].
  final SaleSwapRequest? swap;

  const NewSaleScreen({
    super.key,
    required this.saleRepository,
    required this.shiftRepository,
    required this.inventoryRepository,
    this.creditRepository,
    required this.deviceId,
    required this.currentUser,
    this.onDataChanged,
    this.swap,
  });

  @override
  State<NewSaleScreen> createState() => _NewSaleScreenState();
}

/// One editable sale line: a store-scoped product pick + quantity + price.
class _SaleLine {
  PosInventoryProductMatch? match;

  /// Index into the product's sellable-unit chain: 0 is [Product.unit]
  /// (the biggest unit prices are quoted per), 1..n are [Product.packUnits]
  /// biggest → smallest. Stock always deducts in smallest-unit milliunits
  /// via [unitFactorMilliunits].
  int billedUnitIndex = 0;
  final TextEditingController quantity = TextEditingController();
  final TextEditingController price = TextEditingController();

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
    if (p == null) return '';
    return p.unitLabelAt(billedUnitIndex.clamp(0, p.unitOptionCount - 1));
  }

  /// Smallest-unit milliunits deducted per 1000 billed milliunits — the
  /// value persisted as `sale_items.unit_factor_milliunits`.
  int get unitFactorMilliunits {
    final p = product;
    if (p == null) return 1000;
    return p.unitFactorMilliunitsAt(
      billedUnitIndex.clamp(0, p.unitOptionCount - 1),
    );
  }

  /// Price per billed unit: the unit's configured price when set,
  /// otherwise a proportional share of the biggest-unit catalogue price.
  int priceForUnit() {
    final p = product;
    if (p == null || p.unitOptionCount <= 1) {
      return p?.sellingPriceMinorUnits ?? 0;
    }
    return p.priceForUnitIndex(billedUnitIndex.clamp(0, p.unitOptionCount - 1));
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
  }
}

/// F1 swap checkout context: everything [NewSaleScreen] needs to replace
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
  final int totalMinorUnits;

  const _ReviewLine({
    required this.row,
    required this.quantityMilliunits,
    required this.unitPriceMinorUnits,
    required this.totalMinorUnits,
  });
}

class _NewSaleScreenState extends State<NewSaleScreen> {
  static const _uuid = Uuid();

  /// The id this draft is posted under, kept across retries (WEB-01).
  late final String _draftSaleId = _uuid.v4();

  /// The receipt number fetched for this draft's first post attempt.
  String? _draftReceiptNumber;

  bool _loading = true;
  String? _loadError;
  List<PosSellableStore> _stores = const [];

  /// The store every line sells from. Required before any sale can post.
  PosSellableStore? _store;

  /// Browse list for the selected store (first page of the catalogue).
  List<PosInventoryProductMatch> _storeProducts = const [];
  bool _productsLoading = false;

  final List<_SaleLine> _lines = [_SaleLine()];
  final _reasonController = TextEditingController();
  final _cashController = TextEditingController();
  final _bankController = TextEditingController();

  /// F1: when on, each line gets a "Take now" quantity and the sale is saved
  /// collect_later with the remainder waiting in sale_pickups.
  bool _collectLater = false;
  final List<TextEditingController> _takeNowControllers = [];

  /// The directory customer every sale is booked against. Required on
  /// every sale — walk-in sales use the seeded [walkInCustomerId] record.
  PosCustomer? _creditCustomer;
  List<PosCustomer> _creditCustomers = const [];
  bool _creditCustomersLoaded = false;

  /// Checkout step: 0 = store + items + customer, 1 = payment.
  int _step = 0;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final swap = widget.swap;
    if (swap != null) {
      // A swap replacement is always collect-later and its CASH tender
      // starts at the refund being swapped out (TASK-4.0 clarification 2d).
      _collectLater = true;
      _cashController.text = MoneyUtils.minorUnitsToString(swap.refundMinor);
    }
    _loadStores();
    _loadCreditCustomers();
  }

  /// The directory row every anonymous sale falls back to. Seeded on
  /// first load so a till with an empty directory still has a default.
  static const String walkInCustomerId = 'walk-in';
  static const String walkInCustomerName = 'Walk-in Customer';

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
        _creditCustomers = customers;
        _creditCustomersLoaded = true;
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
        } else {
          _creditCustomer ??= _preferredCustomer(customers);
        }
      });
    } catch (_) {
      // The picker shows an empty list; posting stays disabled because
      // no customer can be selected.
    }
  }

  /// Walk-in is the default customer; fall back to the first directory
  /// entry when the seed could not be written.
  static PosCustomer? _preferredCustomer(List<PosCustomer> customers) {
    for (final c in customers) {
      if (c.id == walkInCustomerId) return c;
    }
    return customers.isEmpty ? null : customers.first;
  }

  /// Opens the credit-customer picker: existing directory entries plus a
  /// "new customer" row that collects name/phone inline.
  Future<void> _pickCreditCustomer(BuildContext anchorContext) async {
    final credit = widget.creditRepository;
    if (credit == null) return;
    if (!_creditCustomersLoaded) await _loadCreditCustomers();
    if (!mounted || !anchorContext.mounted) return;
    final newCustomer = PosCustomer(id: '', name: '', createdAt: _epochDate);
    final picked = await showAnchoredPanel<PosCustomer>(
      context: anchorContext,
      panelBuilder: (panelContext, close) => AnchoredOptionsPanel<PosCustomer>(
        options: [
          for (final c in _creditCustomers)
            AnchoredOption(
              value: c,
              title: c.name,
              subtitle: c.phone,
              leading: Icon(
                CupertinoIcons.person,
                size: 16,
                color: AppDesign.textLo,
              ),
              selected: _creditCustomer?.id == c.id,
            ),
          AnchoredOption(
            value: newCustomer,
            title: 'New customer',
            leading: Icon(
              CupertinoIcons.person_badge_plus,
              size: 16,
              color: AppDesign.accent,
            ),
          ),
        ],
        close: close,
      ),
    );
    if (picked == null || !mounted) return;
    if (picked.id.isNotEmpty) {
      setState(() => _creditCustomer = picked);
      return;
    }
    await _createCreditCustomer(credit);
  }

  static final DateTime _epochDate = DateTime.utc(1970);

  Future<void> _createCreditCustomer(CreditRepository credit) async {
    final nameController = TextEditingController();
    final phoneController = TextEditingController();
    final created = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('New credit customer'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameController,
              autofocus: true,
              decoration: purchasingInputDecoration('Name'),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: phoneController,
              decoration: purchasingInputDecoration('Phone (optional)'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    final name = nameController.text.trim();
    final phone = phoneController.text.trim();
    nameController.dispose();
    phoneController.dispose();
    if (created != true || !mounted) return;
    try {
      // The id is generated here so the new record can be selected
      // unambiguously after the save — names are not unique.
      final id = _uuid.v4();
      await credit.saveCustomer(
        PosCustomer(
          id: id,
          name: name,
          phone: phone.isEmpty ? null : phone,
          createdAt: DateTime.now(),
        ),
      );
      final customers = await credit.listCustomers();
      if (!mounted) return;
      setState(() {
        _creditCustomers = customers;
        for (final c in customers) {
          if (c.id == id) _creditCustomer = c;
        }
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  @override
  void dispose() {
    for (final line in _lines) {
      line.dispose();
    }
    _reasonController.dispose();
    _cashController.dispose();
    _bankController.dispose();
    for (final controller in _takeNowControllers) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _loadStores() async {
    try {
      final stores = await widget.inventoryRepository.getSellableStores();
      if (!mounted) return;
      setState(() {
        _stores = stores;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadError = '$e';
        _loading = false;
      });
    }
  }

  /// Loads the selected store's sellable catalogue (name-ordered first
  /// page). The picker sheet searches deeper on demand; this list backs the
  /// empty-query browse and the per-line stock figures.
  Future<void> _loadStoreProducts(PosSellableStore store) async {
    setState(() => _productsLoading = true);
    try {
      final products = await widget.inventoryRepository.searchProducts(
        storeId: store.id,
        query: '',
        limit: 50,
      );
      if (!mounted || _store?.id != store.id) return;
      setState(() {
        _storeProducts = products;
        _productsLoading = false;
      });
    } catch (_) {
      if (!mounted || _store?.id != store.id) return;
      setState(() {
        _storeProducts = const [];
        _productsLoading = false;
      });
    }
  }

  /// A different store means different stock AND possibly different
  /// catalogue availability: every picked line is dropped back to empty so
  /// no line can silently sell another store's product or quantity.
  void _onStorePicked(PosSellableStore store) {
    setState(() {
      _store = store;
      _error = null;
      for (final line in _lines) {
        line.match = null;
        line.billedUnitIndex = 0;
        line.quantity.clear();
        line.price.clear();
        line.priceIsAuto = false;
      }
    });
    _loadStoreProducts(store);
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
      final qty = MoneyUtils.stringToMilliunits(row.quantity.text.trim());
      if (qty == null || qty <= 0) {
        fail('Enter a quantity greater than zero.');
        continue;
      }
      final price = MoneyUtils.stringToMinorUnits(row.price.text.trim());
      if (price == null || price <= 0) {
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
    return (lines: lines, invalidReason: invalidReason);
  }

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

  /// F1: an auto-picklist store always sells collect-later — the warehouse
  /// picks first and ticking the picklist records the PICKUP, so nothing is
  /// taken at the counter (TASK-4.3).
  bool get _autoPicklistStore => _store?.autoPicklist ?? false;
  bool get _effectiveCollectLater => _collectLater || _autoPicklistStore;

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
    if (loan < 0) return widget.swap == null ? null : 0;
    return loan;
  }

  /// Swap give-back: tendered cash+bank beyond the replacement total, in
  /// minor units. Always 0 outside swap mode.
  int get _swapGiveBack {
    if (widget.swap == null) return 0;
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
  int? _takeNowMilliunits(int index) {
    if (index >= _review.lines.length) return null;
    final text = _takeNowControllers[index].text.trim();
    if (text.isEmpty) return _review.lines[index].quantityMilliunits;
    return MoneyUtils.stringToMilliunits(text);
  }

  bool get _takeNowValid {
    if (!_effectiveCollectLater || _autoPicklistStore) return true;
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
  int _takeNowDefault(int index) {
    if (widget.swap != null || _autoPicklistStore) return 0;
    return _review.lines[index].quantityMilliunits;
  }

  void _syncTakeNowControllers() {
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

  bool get _canPost {
    final reason = _reasonController.text.trim();
    return _canNext &&
        _loanRemainder != null &&
        reason.isNotEmpty &&
        _takeNowValid &&
        // A swap give-back is cash coming out of the refund; the bank
        // tender alone can never exceed the replacement total.
        (_swapGiveBack == 0 || (_bankTender ?? 0) <= _grandTotal);
  }

  Future<void> _post() async {
    if (!_canPost) return;
    final review = _review;
    final store = _store!;
    final cash = _cashTender!;
    final bank = _bankTender!;
    final loan = _loanRemainder!;
    final reason = _reasonController.text.trim();
    setState(() {
      _busy = true;
      _error = null;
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
            final takeNow = _effectiveCollectLater
                ? (_autoPicklistStore ? 0 : _takeNowMilliunits(i))
                : null;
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
              lineDiscountMinorUnits: 0,
              lineTotalMinorUnits: line.totalMinorUnits,
              // The reason/reference rides on the first line's notes — the
              // same audit channel the old single-line flow used — so it
              // syncs end to end without a schema change.
              notes: i == 0 ? reason : null,
            );
          }(),
      ];
      final total = _grandTotal;
      final giveBack = _swapGiveBack;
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
      final method = deriveSalePaymentMethod(salePayments);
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
        collectLater: _effectiveCollectLater,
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
      widget.onDataChanged?.call();
      if (mounted) {
        Navigator.of(context).pop((receiptNumber, null));
      }
    } on CloudInventoryConflictException {
      // The sale committed but its deduction needs owner review — same
      // contract the old flow had: refresh data, do not offer a retry.
      widget.onDataChanged?.call();
      if (mounted) {
        Navigator.of(context).pop((
          'recorded',
          'The sale was recorded, but its stock deduction needs owner '
              'review. Do not enter this sale again.',
        ));
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$e';
        });
      }
    }
  }

  // ------------------------------------------------------------------
  // Build — mirrors NewPurchaseScreen's single-page layout.
  // ------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Step two is a sub-step of the same screen; system back must return
      // to step one rather than popping the route and losing the cart —
      // the same contract the picklist flow keeps. Posting is exempt so
      // the success pop still lands.
      canPop: _step == 0 || _busy,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        setState(() => _step = 0);
      },
      child: Scaffold(
        backgroundColor: AppDesign.bg,
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _header(),
              Expanded(child: _body()),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header() {
    return Container(
      height: 53,
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          Pressable(
            onTap: _busy
                ? null
                : () {
                    if (_step == 1) {
                      setState(() => _step = 0);
                    } else {
                      Navigator.of(context).maybePop();
                    }
                  },
            child: Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppDesign.cardSoft,
                border: Border.all(color: AppDesign.stroke),
              ),
              child: Icon(
                CupertinoIcons.back,
                size: 18,
                color: AppDesign.textLo,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              _step == 0 ? 'New Sale' : 'Payment',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 17,
                fontWeight: FontWeight.w700,
                height: 1.2,
              ),
            ),
          ),
        ],
      ),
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
                'Could not load sellable stores.\n$_loadError',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppDesign.danger, fontSize: 13),
              ),
              const SizedBox(height: 16),
              GlowButton(
                label: 'Retry',
                height: 44,
                expanded: false,
                onPressed: () {
                  setState(() {
                    _loading = true;
                    _loadError = null;
                  });
                  _loadStores();
                },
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
            'No store is enabled for POS sales yet. An owner must classify a '
            'store for direct stock deduction in Inventory first.',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppDesign.textLo, fontSize: 14),
          ),
        ),
      );
    }
    final review = _review;
    return Column(
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_step == 0) ...[
                  _storeSection(),
                  const SizedBox(height: 16),
                  _itemsSection(),
                  const SizedBox(height: 16),
                  _sectionLabel('Customer'),
                  _creditCustomerField(),
                  const SizedBox(height: 16),
                  _totalBox(review.invalidReason),
                ] else ...[
                  _sectionLabel('Payment'),
                  _paymentSplit(),
                  const SizedBox(height: 12),
                  _collectLaterSection(review),
                  const SizedBox(height: 16),
                  _sectionLabel('Reason / Reference'),
                  TextField(
                    controller: _reasonController,
                    textInputAction: TextInputAction.done,
                    style: TextStyle(color: AppDesign.textHi, fontSize: 14),
                    decoration: purchasingInputDecoration(
                      'Why is this sale being recorded?',
                    ),
                    onChanged: (_) => setState(() {
                      if (_error != null) _error = null;
                    }),
                  ),
                  const SizedBox(height: 16),
                  _totalBox(review.invalidReason),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    _error!,
                    style: TextStyle(color: AppDesign.danger, fontSize: 13),
                  ),
                ],
              ],
            ),
          ),
        ),
        _postBar(review.invalidReason),
      ],
    );
  }

  Widget _sectionLabel(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(
      text,
      style: TextStyle(
        color: AppDesign.textLo,
        fontSize: 12,
        fontWeight: FontWeight.w600,
      ),
    ),
  );

  // -- Selling store ----------------------------------------------------

  Widget _storeSection() {
    final store = _store;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel('Selling Store'),
        Builder(
          builder: (anchorContext) => Pressable(
            onTap: _busy ? null : () => _pickStore(anchorContext),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: AppDesign.card,
                borderRadius: BorderRadius.circular(AppDesign.radiusCard),
                border: Border.all(
                  color: store == null ? AppDesign.accent : AppDesign.stroke,
                ),
                boxShadow: AppDesign.cardShadow(),
              ),
              child: Row(
                children: [
                  Icon(
                    CupertinoIcons.house,
                    size: 18,
                    color: store == null
                        ? AppDesign.textFaint
                        : AppDesign.accent,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      store?.name ?? 'Select Store',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: store == null
                            ? AppDesign.textFaint
                            : AppDesign.textHi,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Icon(
                    CupertinoIcons.chevron_down,
                    size: 14,
                    color: AppDesign.textLo,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (store == null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'Stock is deducted from this store only.',
              style: TextStyle(color: AppDesign.textFaint, fontSize: 12),
            ),
          ),
      ],
    );
  }

  Future<void> _pickStore(BuildContext anchorContext) async {
    final picked = await showAnchoredPanel<PosSellableStore>(
      context: anchorContext,
      panelBuilder: (context, close) => AnchoredOptionsPanel<PosSellableStore>(
        options: [
          for (final s in _stores)
            AnchoredOption(
              value: s,
              title: s.name,
              selected: _store?.id == s.id,
            ),
        ],
        close: close,
      ),
    );
    if (picked == null || !mounted) return;
    if (picked.id != _store?.id) _onStorePicked(picked);
  }

  // -- Items ------------------------------------------------------------

  Widget _itemsSection() {
    final store = _store;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel('Items'),
        if (store == null)
          PurchasingCard(
            child: Text(
              'Select a store first — only its stocked products can be sold.',
              style: TextStyle(color: AppDesign.textLo, fontSize: 13),
            ),
          )
        else if (_productsLoading && _storeProducts.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Center(child: CupertinoActivityIndicator()),
          )
        else ...[
          // The fixed-width columns exceed narrow phones — the row block
          // scrolls horizontally, same as the purchase form.
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _columnLabels(),
                const SizedBox(height: 8),
                for (var i = 0; i < _lines.length; i++) ...[
                  _lineRow(_lines[i]),
                  const SizedBox(height: 8),
                ],
              ],
            ),
          ),
          _addItemButton(),
        ],
      ],
    );
  }

  Widget _columnLabels() {
    Widget label(String text, {bool center = false, bool right = false}) {
      return SizedBox(
        width: center || right ? null : _itemWidth,
        child: Text(
          text,
          textAlign: center
              ? TextAlign.center
              : right
              ? TextAlign.right
              : TextAlign.left,
          style: TextStyle(
            color: AppDesign.textLo,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
      );
    }

    return SizedBox(
      height: 32,
      child: Row(
        children: [
          label('Item'),
          const SizedBox(width: _itemQtyGap),
          SizedBox(width: _qtyWidth, child: label('Quantity', center: true)),
          const SizedBox(width: _itemQtyGap),
          SizedBox(width: _unitWidth, child: label('Unit', center: true)),
          const SizedBox(width: _qtyPriceGap),
          SizedBox(width: _priceWidth, child: label('Unit Price', right: true)),
          const SizedBox(width: _totalGap),
          SizedBox(width: _totalWidth, child: label('Total', right: true)),
          const SizedBox(width: _removeGap),
          const SizedBox(width: _removeWidth),
        ],
      ),
    );
  }

  static const double _itemWidth = 190;
  static const double _qtyWidth = 64;
  static const double _unitWidth = 64;
  static const double _priceWidth = 86;
  static const double _totalWidth = 96;
  static const double _removeWidth = 32;
  static const double _fieldHeight = 44;
  static const double _itemQtyGap = 5;
  static const double _qtyPriceGap = 8;
  static const double _totalGap = 22;
  static const double _removeGap = 8;
  static const double _addButtonWidth = 316;
  static const double _addButtonHeight = 36;
  static const double _inputRadius = 10;
  static const double _buttonRadius = 18;

  int? _rowTotal(_SaleLine row) {
    final match = row.match;
    if (match == null) return null;
    final qty = MoneyUtils.stringToMilliunits(row.quantity.text.trim());
    final price = MoneyUtils.stringToMinorUnits(row.price.text.trim());
    if (qty == null || qty <= 0 || price == null || price <= 0) return null;
    return MoneyUtils.tryLineTotalMinorUnits(price, qty);
  }

  Widget _lineRow(_SaleLine row) {
    final total = _rowTotal(row);
    return SizedBox(
      height: _fieldHeight,
      child: Row(
        children: [
          _itemField(row),
          const SizedBox(width: _itemQtyGap),
          _quantityField(row),
          const SizedBox(width: _itemQtyGap),
          _unitChip(row),
          const SizedBox(width: _qtyPriceGap),
          _priceField(row),
          const SizedBox(width: _totalGap),
          SizedBox(
            width: _totalWidth,
            child: total == null
                ? null
                : Text(
                    MoneyUtils.formatBr(total),
                    textAlign: TextAlign.right,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: AppDesign.textHi,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                    ),
                  ),
          ),
          const SizedBox(width: _removeGap),
          _removeButton(row),
        ],
      ),
    );
  }

  Widget _fieldShell({required double width, required Widget child}) {
    return Container(
      width: width,
      height: _fieldHeight,
      decoration: BoxDecoration(
        color: AppDesign.cardSoft,
        borderRadius: BorderRadius.circular(_inputRadius),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10),
      alignment: Alignment.centerLeft,
      child: child,
    );
  }

  Widget _itemField(_SaleLine row) {
    final match = row.match;
    final product = match?.product;
    return Builder(
      builder: (anchorContext) => Pressable(
        onTap: _busy || _store == null
            ? null
            : () => _pickProduct(row, anchorContext),
        child: _fieldShell(
          width: _itemWidth,
          child: Row(
            children: [
              _productThumb(product?.imageData),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      product?.name ?? 'Select Item',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: product == null
                            ? AppDesign.textFaint
                            : AppDesign.textHi,
                        fontSize: 13,
                        height: 1.2,
                      ),
                    ),
                    if (match != null)
                      Text(
                        '${product!.formatStockBreakdown(match.onHandMilliunits)} '
                        'in stock',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppDesign.textFaint,
                          fontSize: 11,
                          height: 1.2,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Icon(
                CupertinoIcons.chevron_down,
                size: 12,
                color: AppDesign.textFaint,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Small square product photo, or a neutral package glyph when the
  /// catalogue row has no image.
  Widget _productThumb(String? imageData) {
    final bytes = imageData == null ? null : base64Decode(imageData);
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: bytes == null
          ? Container(
              width: 26,
              height: 26,
              color: AppDesign.tileFill,
              child: Icon(
                CupertinoIcons.cube_box,
                size: 15,
                color: AppDesign.textFaint,
              ),
            )
          : Image.memory(
              bytes,
              width: 26,
              height: 26,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => Container(
                width: 26,
                height: 26,
                color: AppDesign.tileFill,
                child: Icon(
                  CupertinoIcons.cube_box,
                  size: 15,
                  color: AppDesign.textFaint,
                ),
              ),
            ),
    );
  }

  Widget _quantityField(_SaleLine row) {
    return _fieldShell(
      width: _qtyWidth,
      child: TextField(
        controller: row.quantity,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        textAlign: TextAlign.center,
        textAlignVertical: TextAlignVertical.center,
        style: TextStyle(color: AppDesign.textHi, fontSize: 13, height: 1.2),
        decoration: InputDecoration.collapsed(
          hintText: '0.0',
          hintStyle: TextStyle(
            color: AppDesign.textFaint,
            fontSize: 13,
            height: 1.2,
          ),
        ),
        onChanged: (_) => setState(() {}),
      ),
    );
  }

  /// Billed-unit chip: shows the biggest unit, or the picked smaller
  /// unit. Only products with configured sub-units are tappable.
  Widget _unitChip(_SaleLine row) {
    final product = row.product;
    final hasUnits = product != null && product.unitOptionCount > 1;
    final label = row.billingUnit.isEmpty ? '—' : row.billingUnit;
    final chip = _fieldShell(
      width: _unitWidth,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: product == null ? AppDesign.textFaint : AppDesign.textHi,
                fontSize: 12,
                height: 1.2,
              ),
            ),
          ),
          if (hasUnits) ...[
            const SizedBox(width: 2),
            Icon(
              CupertinoIcons.chevron_down,
              size: 10,
              color: AppDesign.textFaint,
            ),
          ],
        ],
      ),
    );
    if (!hasUnits) return chip;
    return Builder(
      builder: (anchorContext) => Pressable(
        onTap: _busy ? null : () => _pickUnit(row, anchorContext),
        child: chip,
      ),
    );
  }

  Widget _priceField(_SaleLine row) {
    return _fieldShell(
      width: _priceWidth,
      child: TextField(
        controller: row.price,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        textAlign: TextAlign.right,
        textAlignVertical: TextAlignVertical.center,
        style: TextStyle(color: AppDesign.textHi, fontSize: 13, height: 1.2),
        decoration: InputDecoration.collapsed(
          hintText: 'Price',
          hintStyle: TextStyle(
            color: AppDesign.textFaint,
            fontSize: 13,
            height: 1.2,
          ),
        ),
        onChanged: (_) {
          row.priceIsAuto = false;
          setState(() {});
        },
      ),
    );
  }

  Widget _removeButton(_SaleLine row) {
    return Pressable(
      onTap: _busy
          ? null
          : () => setState(() {
              _lines.remove(row);
              row.dispose();
              if (_lines.isEmpty) _lines.add(_SaleLine());
            }),
      child: Container(
        width: _removeWidth,
        height: _removeWidth,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: AppDesign.cardSoft,
          border: Border.all(color: AppDesign.stroke),
        ),
        child: Icon(CupertinoIcons.clear, size: 14, color: AppDesign.textLo),
      ),
    );
  }

  void _addLine() => setState(() => _lines.add(_SaleLine()));

  Future<void> _pickProduct(_SaleLine row, BuildContext anchorContext) async {
    final store = _store;
    if (store == null) return;
    final match = await showAnchoredPanel<PosInventoryProductMatch>(
      context: anchorContext,
      width: 320,
      panelBuilder: (context, close) => _ProductPickerPanel(
        inventoryRepository: widget.inventoryRepository,
        storeId: store.id,
        storeName: store.name,
        initialProducts: _storeProducts,
        close: close,
      ),
    );
    if (match == null || !mounted) return;
    setState(() {
      row.match = match;
      row.billedUnitIndex = 0;
      row.quantity.clear();
      row.price.text = MoneyUtils.minorUnitsToString(
        match.product.sellingPriceMinorUnits,
      );
      row.priceIsAuto = true;
      _error = null;
    });
  }

  /// Unit picker: the biggest unit plus every smaller unit in the chain,
  /// biggest → smallest. Switching the billed unit re-derives an untouched
  /// price from the catalogue (per-biggest-unit) price; a hand-typed price
  /// is never overwritten.
  Future<void> _pickUnit(_SaleLine row, BuildContext anchorContext) async {
    final product = row.product;
    if (product == null || product.unitOptionCount <= 1) return;
    final selected = await showAnchoredPanel<int>(
      context: anchorContext,
      width: 230,
      panelBuilder: (context, close) => AnchoredOptionsPanel<int>(
        options: [
          for (var i = 0; i < product.unitOptionCount; i++)
            AnchoredOption(
              value: i,
              title: product.unitLabelAt(i),
              subtitle: i == 0
                  ? 'Biggest unit · '
                        '${MoneyUtils.formatBr(product.priceForUnitIndex(0))}'
                  : '1 ${product.parentUnitLabelAt(i)} = '
                        '${MoneyUtils.milliunitsToString(product.packUnits[i - 1].factorMilliunits)} '
                        '${product.unitLabelAt(i)} · '
                        '${MoneyUtils.formatBr(product.priceForUnitIndex(i))}',
              selected: row.billedUnitIndex == i,
            ),
        ],
        close: close,
      ),
    );
    if (selected == null || !mounted) return;
    setState(() {
      row.billedUnitIndex = selected;
      if (row.priceIsAuto) {
        row.price.text = MoneyUtils.minorUnitsToString(row.priceForUnit());
      }
      _error = null;
    });
  }

  Widget _addItemButton() {
    return Pressable(
      onTap: _busy || _store == null ? null : _addLine,
      child: Container(
        width: _addButtonWidth,
        height: _addButtonHeight,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(_buttonRadius),
          border: Border.all(color: AppDesign.accent),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(CupertinoIcons.add, size: 14, color: AppDesign.accent),
            const SizedBox(width: 8),
            Text(
              'Add Item',
              style: TextStyle(
                color: AppDesign.accent,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // -- Total + post ------------------------------------------------------

  /// The directory-customer selector on step 1. Every sale is booked
  /// against a customer record — walk-in is preselected — so the picker
  /// never clears back to "none".
  Widget _creditCustomerField() {
    final customer = _creditCustomer;
    final repo = widget.creditRepository;
    return Builder(
      builder: (anchorContext) => InkWell(
        onTap: repo == null || widget.swap != null
            ? null
            : () => _pickCreditCustomer(anchorContext),
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: AppDesign.cardSoft,
            borderRadius: BorderRadius.circular(AppDesign.radiusCard),
            border: Border.all(
              color: customer == null ? AppDesign.warning : AppDesign.stroke,
            ),
          ),
          child: Row(
            children: [
              Icon(
                CupertinoIcons.person,
                size: 18,
                color: customer == null ? AppDesign.warning : AppDesign.textLo,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  customer?.name ??
                      (repo == null
                          ? 'Customer directory unavailable'
                          : 'Select customer *'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: customer == null
                        ? AppDesign.warning
                        : AppDesign.textHi,
                    fontSize: 14,
                    fontWeight: customer == null
                        ? FontWeight.w600
                        : FontWeight.w400,
                  ),
                ),
              ),
              Icon(
                CupertinoIcons.chevron_down,
                size: 16,
                color: AppDesign.textLo,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _collectLaterSection(
    ({List<_ReviewLine> lines, String? invalidReason}) review,
  ) {
    final locked = _autoPicklistStore || widget.swap != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          value: _effectiveCollectLater,
          title: Text(
            'Collect later',
            style: TextStyle(color: AppDesign.textHi, fontSize: 14),
          ),
          onChanged: locked
              ? null
              : (value) {
                  setState(() {
                    _collectLater = value;
                    if (value) _syncTakeNowControllers();
                    _error = null;
                  });
                },
        ),
        if (_autoPicklistStore)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              'This store is picked by the warehouse: the sale is '
              'collect-later and ticking the picklist records the pickup.',
              style: TextStyle(color: AppDesign.textLo, fontSize: 11),
            ),
          ),
        if (_effectiveCollectLater) ...[
          for (var i = 0; i < review.lines.length; i++) ...[
            Text(
              'Take now — ${review.lines[i].row.product?.name ?? 'Line ${i + 1}'} '
              '(${review.lines[i].row.billingUnit})',
              style: TextStyle(color: AppDesign.textLo, fontSize: 12),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _takeNowControllers[i],
              enabled: !_autoPicklistStore,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              style: TextStyle(color: AppDesign.textHi, fontSize: 14),
              decoration: purchasingInputDecoration('Take now'),
              onChanged: (_) => setState(() => _error = null),
            ),
            const SizedBox(height: 10),
          ],
        ],
      ],
    );
  }

  /// Cash + bank entry with the loan remainder computed live. The cashier
  /// only types what was actually tendered; whatever is left becomes the
  /// customer's outstanding credit (LOAN payment row).
  Widget _paymentSplit() {
    Widget tenderField(String label, TextEditingController controller) {
      return TextField(
        controller: controller,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        style: TextStyle(color: AppDesign.textHi, fontSize: 14),
        decoration: purchasingInputDecoration(label),
        onChanged: (_) => setState(() => _error = null),
      );
    }

    final loan = _loanRemainder;
    final collected = (_cashTender ?? 0) + (_bankTender ?? 0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: tenderField('Cash received', _cashController)),
            const SizedBox(width: 12),
            Expanded(child: tenderField('Bank transfer', _bankController)),
          ],
        ),
        const SizedBox(height: 10),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: AppDesign.cardSoft,
            borderRadius: BorderRadius.circular(AppDesign.radiusCard),
            border: Border.all(color: AppDesign.stroke),
          ),
          child: Row(
            children: [
              Text(
                'Collected',
                style: TextStyle(color: AppDesign.textLo, fontSize: 13),
              ),
              const Spacer(),
              Flexible(
                child: Text(
                  MoneyUtils.formatBr(collected),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    color: AppDesign.textHi,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              const SizedBox(width: 16),
              Text(
                'Loan',
                style: TextStyle(color: AppDesign.textLo, fontSize: 13),
              ),
              const Spacer(),
              Flexible(
                child: Text(
                  loan == null
                      ? '—'
                      : loan == 0
                      ? 'Paid'
                      : MoneyUtils.formatBr(loan),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    color: loan == null || loan == 0
                        ? AppDesign.textLo
                        : AppDesign.warning,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
        ),
        if (loan != null && loan > 0)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'The unpaid balance is added to '
              '${_creditCustomer?.name ?? 'the customer'}\'s credit.',
              style: TextStyle(color: AppDesign.textLo, fontSize: 11),
            ),
          ),
        if (widget.swap != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              _swapGiveBack > 0
                  ? 'The refund exceeds this sale — give back '
                        '${MoneyUtils.formatBr(_swapGiveBack)}.'
                  : 'Difference to settle: '
                        '${MoneyUtils.formatBr(
                          _grandTotal -
                              ((_cashTender ?? 0) + (_bankTender ?? 0)),
                        )}.',
              style: TextStyle(color: AppDesign.textLo, fontSize: 11),
            ),
          ),
      ],
    );
  }

  Widget _totalBox(String? invalidReason) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: AppDesign.cardSoft,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: Row(
        children: [
          Text(
            'Total',
            style: TextStyle(
              color: AppDesign.textHi,
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
          const Spacer(),
          Flexible(
            child: Text(
              MoneyUtils.formatBr(_grandTotal),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
              style: TextStyle(
                color: AppDesign.success,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _postBar(String? invalidReason) {
    final onPaymentStep = _step == 1;
    final enabled = onPaymentStep ? _canPost : _canNext;
    final reason = _reasonController.text.trim();
    final hint =
        invalidReason ??
        (_store == null
            ? 'Select a store.'
            : _creditCustomer == null
            ? 'Select a customer.'
            : !onPaymentStep
            ? null
            : _loanRemainder == null
            ? 'Cash + bank cannot exceed the total.'
            : reason.isEmpty
            ? 'Enter a reason for this sale.'
            : null);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hint != null && !enabled)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  hint,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppDesign.textLo, fontSize: 12),
                ),
              ),
            SizedBox(
              width: double.infinity,
              height: 46,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: AppDesign.accent,
                  disabledBackgroundColor: AppDesign.cardSoft,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18),
                  ),
                ),
                onPressed: enabled
                    ? (onPaymentStep ? _post : _enterPaymentStep)
                    : null,
                child: _busy
                    ? const CupertinoActivityIndicator()
                    : Text(
                        onPaymentStep ? 'Complete Sale' : 'Next',
                        style: TextStyle(
                          color: enabled
                              ? AppDesign.onBlue
                              : AppDesign.textFaint,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Store picker bottom sheet — same chrome as the purchase store picker.
/// Store-scoped product picker shown as a compact anchored dropdown.
/// Shows the product image, name, unit, catalogue selling price and the
/// stock on hand in the selected store — never the purchase/cost price.
/// Typing debounces a server-side search so products beyond the first
/// browse page stay reachable.
class _ProductPickerPanel extends StatefulWidget {
  final PosInventoryRepository inventoryRepository;
  final String storeId;
  final String storeName;
  final List<PosInventoryProductMatch> initialProducts;
  final void Function(PosInventoryProductMatch? match) close;

  const _ProductPickerPanel({
    required this.inventoryRepository,
    required this.storeId,
    required this.storeName,
    required this.initialProducts,
    required this.close,
  });

  @override
  State<_ProductPickerPanel> createState() => _ProductPickerPanelState();
}

class _ProductPickerPanelState extends State<_ProductPickerPanel> {
  final _search = TextEditingController();
  Timer? _debounce;
  int _seq = 0;
  List<PosInventoryProductMatch> _results = const [];
  bool _searching = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _results = widget.initialProducts;
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _onQueryChanged(String value) {
    _debounce?.cancel();
    final query = value.trim();
    final seq = ++_seq;
    if (query.isEmpty) {
      setState(() {
        _results = widget.initialProducts;
        _searching = false;
        _error = null;
      });
      return;
    }
    setState(() => _searching = true);
    _debounce = Timer(const Duration(milliseconds: 300), () async {
      try {
        final matches = await widget.inventoryRepository.searchProducts(
          storeId: widget.storeId,
          query: query,
          limit: 50,
        );
        if (!mounted || seq != _seq) return;
        setState(() {
          _results = matches;
          _searching = false;
          _error = null;
        });
      } catch (_) {
        if (!mounted || seq != _seq) return;
        setState(() {
          _results = const [];
          _searching = false;
          _error = 'Product search failed. Try again.';
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 300,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
            child: Container(
              height: 32,
              decoration: BoxDecoration(
                color: AppDesign.cardSoft,
                borderRadius: BorderRadius.circular(8),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              alignment: Alignment.centerLeft,
              child: TextField(
                key: const Key('product_picker_search'),
                controller: _search,
                autofocus: true,
                style: TextStyle(color: AppDesign.textHi, fontSize: 13),
                decoration: InputDecoration.collapsed(
                  hintText: 'Search ${widget.storeName} stock',
                  hintStyle: TextStyle(
                    color: AppDesign.textFaint,
                    fontSize: 13,
                  ),
                ),
                onChanged: _onQueryChanged,
              ),
            ),
          ),
          Expanded(
            child: _searching && _results.isEmpty
                ? const Center(child: CupertinoActivityIndicator())
                : _results.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        _error ??
                            (widget.initialProducts.isEmpty &&
                                    _search.text.trim().isEmpty
                                ? 'No products stocked in '
                                      '${widget.storeName} yet.'
                                : 'No matching products'),
                        textAlign: TextAlign.center,
                        style: TextStyle(color: AppDesign.textLo, fontSize: 13),
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                    itemCount: _results.length,
                    separatorBuilder: (_, _) =>
                        Divider(height: 1, color: AppDesign.stroke),
                    itemBuilder: (context, i) => _matchTile(_results[i]),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _matchTile(PosInventoryProductMatch match) {
    final product = match.product;
    final stockLabel =
        '${product.formatStockBreakdown(match.onHandMilliunits)} in stock';
    final imageBytes = product.imageData == null
        ? null
        : base64Decode(product.imageData!);
    return InkWell(
      onTap: () => widget.close(match),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: imageBytes == null
                  ? Container(
                      width: 36,
                      height: 36,
                      color: AppDesign.tileFill,
                      child: Icon(
                        CupertinoIcons.cube_box,
                        size: 18,
                        color: AppDesign.textFaint,
                      ),
                    )
                  : Image.memory(
                      imageBytes,
                      width: 36,
                      height: 36,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => Container(
                        width: 36,
                        height: 36,
                        color: AppDesign.tileFill,
                      ),
                    ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    product.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: AppDesign.textHi,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'per ${product.unit} · '
                    '${MoneyUtils.formatBr(product.sellingPriceMinorUnits)} · '
                    '$stockLabel',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: AppDesign.textLo, fontSize: 12),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
