import 'dart:math' show min;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:uuid/uuid.dart';

import '../../core/feedback/feedback.dart';
import '../../core/payments/money_back.dart';
import '../../core/pickers/pickers.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/templates/bulk_order_print.dart';
import '../../core/take/take_widgets.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import 'bulk_orders_screen.dart';

/// Faktur editor / detail.
///
/// Create: fixed customer, a required store, empty quantities, read-only
/// prices, and the totals card with the workers' price and previous balance.
/// Detail: item statuses, line menu, Mark paid, Release, and the steps
/// Created → Released → Loading → Finished. The store is fixed once created.
class BulkOrderEditorScreen extends StatefulWidget {
  final BulkOrderRepository repository;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? posInventory;
  final User currentUser;

  /// Null creates a new order; otherwise loads [order] by id.
  final BulkOrder? order;

  /// The bulk-order customer the new order is for (fixed).
  final PosCustomer? customer;
  final VoidCallback? onOpenCustomer;

  const BulkOrderEditorScreen({
    super.key,
    required this.repository,
    required this.currentUser,
    this.creditRepository,
    this.posInventory,
    this.order,
    this.customer,
    this.onOpenCustomer,
  });

  @override
  State<BulkOrderEditorScreen> createState() => _BulkOrderEditorScreenState();
}

class _LineEdit {
  /// The line's id until it is saved. One id for every press, or a save whose
  /// answer got lost adds the line twice.
  final String newId = const Uuid().v4();
  BulkOrderLine? original;
  Product? product;
  int? billedUnitIndex = 0;
  int? onHandMilli;
  bool priceIsAuto = false;

  /// The customer/selling price for the current unit before an owner edit.
  int basePriceMinor = 0;

  /// Workers' price per billed unit, from the product (scaled for the
  /// unit). Stored on the line, never shown as a column.
  int workersMinor = 0;
  final TextEditingController qty = TextEditingController();
  final TextEditingController price = TextEditingController();
  final FocusNode qtyFocus = FocusNode();

  void dispose() {
    qty.dispose();
    price.dispose();
    qtyFocus.dispose();
  }

  String get productId => product?.id ?? original?.productId ?? '';

  String get name => product?.name ?? original?.productNameSnapshot ?? '';

  int get unitFactorMilliunits =>
      product?.unitFactorMilliunitsAt(billedUnitIndex ?? 0) ??
      original?.unitFactorMilliunits ??
      1000;

  String get unitLabel =>
      billedUnitIndex == null ? '' : product?.unitLabelAt(billedUnitIndex!) ?? original?.unitLabel ?? '';

  int get quantityMilli => MoneyUtils.stringToMilliunits(qty.text.trim()) ?? 0;

  int get unitPriceMinor =>
      MoneyUtils.stringToMinorUnits(price.text.trim()) ?? 0;

  /// Row total = qty × unit price. Works for rows loaded from a saved
  /// order even before (or without) their product resolving — the round-2
  /// editor returned 0 here when `product` was null.
  int get lineTotalMinor {
    final milli = quantityMilli;
    if (milli <= 0) return 0;
    return MoneyUtils.tryLineTotalMinorUnits(unitPriceMinor, milli) ?? 0;
  }

  int get workersTotalMinor {
    final milli = quantityMilli;
    if (milli <= 0) return 0;
    return MoneyUtils.tryLineTotalMinorUnits(workersMinor, milli) ?? 0;
  }
}

class _BulkOrderEditorScreenState extends State<BulkOrderEditorScreen> {
  /// The new faktur's id, the same for every press: a save whose answer got
  /// lost must not make a second faktur.
  final String _newId = const Uuid().v4();

  BulkOrder? _order;
  List<BulkOrder> _customerOrders = const [];
  final _front = TextEditingController();
  bool _discountOn = false;
  String _cityName = '';
  final List<_LineEdit> _lines = [];
  final FocusNode _searchFocus = FocusNode();
  PosCustomer? _customer;
  PosSellableStore? _store;
  List<PosCustomer> _customers = const [];
  List<PosSellableStore> _stores = const [];
  bool _oldOrder = false;
  bool _loading = true;
  String? _loadError;

  bool get _isOwner => widget.currentUser.role == 'OWNER';
  bool _may(String action) => widget.currentUser.mayDo(action);
  bool get _canEnter => _isOwner || widget.currentUser.can('bulk_orders');

  bool get _anythingTaken {
    final o = _order;
    if (o == null) return false;
    return o.lines.any(
      (l) => !l.isDeleted && BulkOrderMath.taken(l, o.takes) > 0,
    );
  }

  /// Create and edit before release = owner or cashier with
  /// 'bulk_orders'; edit after release = owner.
  bool get _canEdit {
    final o = _order;
    if (o == null) return _canEnter;
    if (!o.isOpen || o.archivedAt != null) return false;
    if (o.isReleased) return _may('faktur_edit_released');
    return _canEnter;
  }

  @override
  void initState() {
    super.initState();
    _order = widget.order;
    _discountOn = widget.order?.discountOn ?? false;
    final front = widget.order?.frontBalance ?? 0;
    _front.text = front == 0 ? '' : MoneyUtils.minorUnitsToString(front);
    _initAsync();
  }

  @override
  void dispose() {
    for (final e in _lines) {
      e.dispose();
    }
    _searchFocus.dispose();
    _front.dispose();
    super.dispose();
  }

  Future<void> _initAsync() async {
    try {
      final credit = widget.creditRepository;
      if (credit != null) {
        _customers = await credit.listCustomers();
      }
      final inv = widget.posInventory;
      if (inv != null) {
        _stores = await inv.getSellableStores();
      }
      final existing = widget.order;
      if (existing != null) {
        final fresh = await widget.repository.get(existing.id);
        _order = fresh;
        _customer = _customers
            .where((c) => c.id == fresh.customerId)
            .firstOrNull;
        try {
          final onList = await widget.repository.listBulkCustomers();
          _oldOrder = !onList.any((b) => b.customer.id == fresh.customerId);
        } catch (_) {
          _oldOrder = _customer == null;
        }
        _store = _stores.where((s) => s.id == fresh.storeId).firstOrNull;
        await _loadCustomerOrders(fresh.customerId);
        await _loadCityName(fresh.customerId);
        await _hydrateLines(fresh);
      } else {
        _customer = widget.customer;
        if (_customer != null) {
          // Not caught here: a wrong price is worse than no page.
          final onList = await widget.repository.listBulkCustomers();
          _discountOn = onList.any(
            (b) => b.customer.id == _customer!.id && b.discountOn,
          );
          await _loadCustomerOrders(_customer!.id);
          await _loadCityName(_customer!.id);
        }
      }
    } catch (e) {
      _loadError = friendlyError(e);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _loadCustomerOrders(String customerId) async {
    try {
      final all = await widget.repository.list();
      _customerOrders = [
        for (final o in all)
          if (o.customerId == customerId) o,
      ];
    } catch (_) {
      _customerOrders = const [];
    }
  }

  Future<void> _loadCityName(String customerId) async {
    try {
      final cities = await widget.repository.listCities();
      final onList = await widget.repository.listBulkCustomers();
      final b = onList.where((x) => x.customer.id == customerId).firstOrNull;
      final city = b?.cityId == null
          ? null
          : cities.where((c) => c.id == b!.cityId).firstOrNull;
      _cityName = city?.name ?? '';
    } catch (_) {
      _cityName = '';
    }
  }

  /// The base price for a line's unit. The customer's fixed
  /// price per biggest unit when set (scaled down the unit chain), else the
  /// product's selling price for that unit.
  int _basePriceFor(Product product, int unitIndex) {
    if (_discountOn && (product.discountPriceMinorUnits ?? 0) > 0) {
      return CostMath.scaleByRatio(product.discountPriceMinorUnits!,
          product.unitFactorMilliunitsAt(unitIndex), product.unitFactorMilliunitsAt(0));
    }
    return product.priceForUnitIndex(unitIndex);
  }

  /// Rebuilds the editable rows from [order] and resolves each row's
  /// product (unit chain, stock) from the order's store.
  Future<void> _hydrateLines(BulkOrder order) async {
    for (final e in _lines) {
      e.dispose();
    }
    _lines.clear();
    final sorted = [...order.lines]
      ..sort((a, b) => a.lineNo.compareTo(b.lineNo));
    for (final line in sorted) {
      if (line.isDeleted) continue;
      final e = _LineEdit()
        ..original = line
        ..workersMinor = line.workersPriceMinorUnits;
      e.qty.text = MoneyUtils.milliunitsToString(
        line.quantityMilliunits - line.cancelledMilliunits,
      );
      e.price.text = MoneyUtils.minorUnitsToString(line.unitPriceMinorUnits);
      e.basePriceMinor = line.unitPriceMinorUnits;
      _lines.add(e);
    }
    final inv = widget.posInventory;
    if (inv == null) return;
    for (final e in _lines) {
      final line = e.original!;
      try {
        final matches = await inv.searchProducts(
          storeId: order.storeId,
          query: line.productNameSnapshot,
          limit: 10,
        );
        for (final m in matches) {
          if (m.product.id != line.productId) continue;
          e.product = m.product;
          e.onHandMilli = m.onHandMilliunits;
          for (var i = 0; i < m.product.unitOptionCount; i++) {
            if (m.product.unitFactorMilliunitsAt(i) ==
                line.unitFactorMilliunits) {
              e.billedUnitIndex = i;
              break;
            }
          }
          e.basePriceMinor = _basePriceFor(m.product, e.billedUnitIndex ?? 0);
          e.priceIsAuto = line.unitPriceMinorUnits == e.basePriceMinor;
          break;
        }
      } catch (_) {
        // The stored snapshot (name, unit, factor, prices) still renders
        // the row and its total.
      }
    }
  }

  // ------------------------------------------------------------ totals --
  /// When the save that got no answer was made. It may have arrived: under the
  /// same time the server takes it again, and does not blame someone else.
  DateTime? _unanswered;

  BulkOrder _draftOrder() {
    final now = _unanswered ?? DateTime.now();
    final base = _order;
    return BulkOrder(
      id: base?.id ?? _newId,
      orderNo: base?.orderNo,
      customerId: _customer?.id ?? '',
      storeId: _store?.id ?? '',
      status: base?.status ?? 'OPEN',
      note: base?.note,
      frontBalance: MoneyUtils.stringToMinorUnits(_front.text) ?? 0,
      discountOn: _discountOn,
      archivedAt: base?.archivedAt, archivedBy: base?.archivedBy,
      restMovedAt: base?.restMovedAt, restMovedBy: base?.restMovedBy,
      createdBy: base?.createdBy ?? widget.currentUser.id,
      createdAt: base?.createdAt ?? now,
      updatedAt: now,
      basedOn: base?.updatedAt,
      checkedAt: base?.checkedAt,
      checkedBy: base?.checkedBy,
      paidStepAt: base?.paidStepAt,
      paidStepBy: base?.paidStepBy,
      releasedAt: base?.releasedAt,
      releasedBy: base?.releasedBy,
      cancelledAt: base?.cancelledAt,
      cancelledBy: base?.cancelledBy,
      customerName: _customer?.name ?? base?.customerName,
      lines: _draftLines(),
      takes: base?.takes ?? const [],
      payments: base?.payments ?? const [],
    );
  }

  List<BulkOrderLine> _draftLines() {
    final now = DateTime.now();
    final orderId = _order?.id ?? '';
    final out = <BulkOrderLine>[];
    var no = 0;
    for (final e in _lines) {
      final original = e.original;
      if (e.product == null && original == null) continue;
      final qtyMilli = e.quantityMilli;
      if (qtyMilli <= 0) continue;
      no++;
      out.add(
        BulkOrderLine(
          id: original?.id ?? e.newId,
          orderId: orderId,
          lineNo: no,
          productId: e.productId,
          productNameSnapshot: e.name,
          unitLabel: e.unitLabel.isEmpty ? null : e.unitLabel,
          unitFactorMilliunits: e.unitFactorMilliunits,
          // The stored quantity includes what was cancelled; the editor
          // shows only the live part.
          quantityMilliunits: qtyMilli + (original?.cancelledMilliunits ?? 0),
          listPriceMinorUnits:
              original?.listPriceMinorUnits ??
              e.product?.priceForUnitIndex(e.billedUnitIndex ?? 0) ??
              0,
          unitPriceMinorUnits: e.unitPriceMinor,
          workersPriceMinorUnits: e.workersMinor,
          unitCostMm: original?.unitCostMm,
          cancelledMilliunits: original?.cancelledMilliunits ?? 0,
          createdAt: original?.createdAt ?? now,
          updatedAt: now,
          deletedAt: original?.deletedAt,
        ),
      );
    }
    // Soft-delete live lines the editor dropped.
    final kept = {for (final l in out) l.id};
    for (final line in _order?.lines ?? const <BulkOrderLine>[]) {
      if (!line.isDeleted && !kept.contains(line.id)) {
        out.add(
          BulkOrderLine(
            id: line.id,
            orderId: line.orderId,
            lineNo: line.lineNo,
            productId: line.productId,
            productNameSnapshot: line.productNameSnapshot,
            unitLabel: line.unitLabel,
            unitFactorMilliunits: line.unitFactorMilliunits,
            quantityMilliunits: line.quantityMilliunits,
            listPriceMinorUnits: line.listPriceMinorUnits,
            unitPriceMinorUnits: line.unitPriceMinorUnits,
            workersPriceMinorUnits: line.workersPriceMinorUnits,
            unitCostMm: line.unitCostMm,
            cancelledMilliunits: line.cancelledMilliunits,
            createdAt: line.createdAt,
            updatedAt: line.updatedAt,
            deletedAt: DateTime.now(),
          ),
        );
      }
    }
    return out;
  }

  int get _itemsTotal => _lines.fold<int>(0, (s, e) => s + e.lineTotalMinor);
  int get _grandTotal =>
      _itemsTotal +
      _workersTotal +
      (MoneyUtils.stringToMinorUnits(_front.text) ?? 0);

  int get _workersTotal =>
      _lines.fold<int>(0, (s, e) => s + e.workersTotalMinor);

  /// "duket 20 × 60 · sugar 10 × 60"
  String get _workersBreakdown => [
    for (final e in _lines)
      if (e.workersMinor > 0 && e.quantityMilli > 0)
        '${e.name} ${MoneyUtils.milliunitsToString(e.quantityMilli)} × '
            '${formatMoney(e.workersMinor)}',
  ].join(' · ');

  bool get _dirty {
    final o = _order;
    if (o == null) return _lines.isNotEmpty;
    final live = o.lines.where((l) => !l.isDeleted).toList();
    if (live.length != _lines.length) return true;
    if (_customer?.id != o.customerId || _store?.id != o.storeId || _discountOn != o.discountOn || (MoneyUtils.stringToMinorUnits(_front.text) ?? 0) != o.frontBalance) return true;
    for (final e in _lines) {
      final line = e.original;
      if (line == null) return true;
      if (e.quantityMilli !=
              line.quantityMilliunits - line.cancelledMilliunits ||
          e.unitPriceMinor != line.unitPriceMinorUnits ||
          e.unitFactorMilliunits != line.unitFactorMilliunits) {
        return true;
      }
    }
    return false;
  }

  /// An existing faktur keeps its store; the owner may have turned it off since.
  String get _noStoreHint => _order == null
      ? 'Choose a store first.'
      : 'Its store is turned off. Turn it on in Stores.';

  String? get _saveProblem {
    if (_customer == null) return 'Pick a saved customer.';
    if (_store == null) return _noStoreHint;
    final live = _lines.where((e) => e.product != null || e.original != null);
    if (live.isEmpty) return 'Add at least one item.';
    for (final e in live) {
      if (e.billedUnitIndex == null) return 'Pick the unit of ${e.name} to go on.';
      if (e.quantityMilli <= 0) return 'Enter a quantity for ${e.name}.';
      if (moneyUnreadable(e.price)) return 'Enter a valid price for ${e.name}.';
      if (_lineOverStock(e)) {
        final product = e.product!;
        return 'Only ${product.formatStockBreakdown(e.onHandMilli!)} '
            'in ${_store?.name ?? ''}';
      }
      final original = e.original;
      if (original != null && _order != null) {
        final taken = BulkOrderMath.taken(original, _order!.takes);
        if (e.quantityMilli < taken) {
          return '${e.name}: ${MoneyUtils.milliunitsToString(taken)} '
              'already taken.';
        }
      }
    }
    return null;
  }

  // ------------------------------------------------------------ save -----
  Future<void> _save({RefundWay? refund}) async {
    if (_front.text.trim().isNotEmpty &&
        MoneyUtils.stringToMinorUnits(_front.text) == null) {
      await showResult(context, ok: false, title: 'Faktur not saved',
          detail: 'የፊት ቀሪ must be a non-negative amount.');
      return;
    }
    final order = _draftOrder();
    _unanswered = order.updatedAt;
    final isNew = _order == null;
    // Prices are fixed on create; the below-cost confirm only applies
    // when the owner changes a price on an existing faktur.
    if (!isNew && _may('faktur_price') && refund == null) {
      final belowCost = <String>[];
      for (final e in _lines) {
        final product = e.product;
        final avg = product?.avgCostMm;
        if (product == null || avg == null) continue;
        if (e.quantityMilli <= 0) continue;
        final cost = CostMath.priceForUnitMinor(avg, e.unitFactorMilliunits);
        if (e.unitPriceMinor < cost) {
          belowCost.add(
            '${product.name}: price ${formatMoney(e.unitPriceMinor)} '
            'is below cost (${formatMoney(cost)})',
          );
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
    }
    try {
      await widget.repository.save(
        order: order,
        userId: widget.currentUser.id,
        refundMethod: refund?.method,
        refundCashMinor: refund?.cashMinor ?? 0,
        bankName: refund?.bankName,
      );
    } catch (e) {
      if (!mounted) return;
      final msg = friendlyError(e);
      if (refund == null && msg.contains('Refund needed')) {
        final paid = _order!.totals.paid;
        final way = await askMoneyBack(
          context,
          title: 'Refund needed',
          message:
              'The customer paid ${MoneyUtils.formatBr(paid)} and the faktur '
              'is now less than that.',
          total: BulkOrderMath.refundNeeded(order.totals),
          confirmLabel: 'Save and refund',
        );
        if (way != null && mounted) await _save(refund: way);
        return;
      }
      await showResult(
        context,
        ok: false,
        title: isNew ? 'Faktur not saved' : 'Changes not saved',
        detail: msg,
      );
      return;
    }
    _unanswered = null;
    if (!mounted) return;
    if (isNew) {
      try {
        final fresh = await widget.repository.get(order.id);
        await _loadCustomerOrders(fresh.customerId);
        await _hydrateLines(fresh);
        if (!mounted) return;
        setState(() => _order = fresh);
        await showResult(
          context,
          ok: true,
          title: 'Faktur ${fresh.numberLabel} created',
          detail:
              '${_customer?.name ?? ''} · '
              '${MoneyUtils.formatBr(_grandTotal)}',
        );
      } catch (e) {
        if (!mounted) return;
        await showResult(
          context,
          ok: true,
          title: 'Faktur saved',
          detail: friendlyError(e),
        );
      }
    } else {
      await showResult(
        context,
        ok: true,
        title: 'Changes saved',
        detail:
            '${_customer?.name ?? ''} · '
            '${MoneyUtils.formatBr(_grandTotal)}',
      );
      if (mounted) await _reload();
    }
  }

  // ------------------------------------------------------- order actions --
  Future<void> _undoGive(BulkOrderLine line) async {
    await showTakeQuantitySheet(
      context,
      title: line.productNameSnapshot,
      unitLabel: line.unitLabel ?? '',
      maxMilli: BulkOrderMath.taken(line, _order!.takes),
      confirmLabel: 'Undo give',
      onConfirm: (milli) async {
        final qty =
            '${MoneyUtils.milliunitsToString(milli)} ${line.unitLabel ?? ''}'
                .trim();
        final yes = await confirmAction(
          context,
          title: 'Undo giving $qty of ${line.productNameSnapshot}?',
          message: 'The list opens again.',
          confirmLabel: 'Undo give',
          danger: true,
        );
        if (!yes || !mounted) return false;
        final done = await runAction<bool>(
          context,
          action: () async {
            await widget.repository.untake(
              lineId: line.id,
              quantityMilliunits: milli,
              userId: widget.currentUser.id,
            );
            return true;
          },
          successTitle: 'Give undone',
          successDetail: (_) => line.productNameSnapshot,
          failTitle: 'Could not undo give',
        );
        if (done == true && mounted) await _reload();
        return done == true;
      },
    );
  }

  Future<void> _reload() async {
    final id = _order?.id;
    if (id == null) return;
    try {
      final fresh = await widget.repository.get(id);
      await _loadCustomerOrders(fresh.customerId);
      await _hydrateLines(fresh);
      if (!mounted) return;
      _unanswered = null;
      setState(() => _order = fresh);
    } catch (e) {
      if (!mounted) return;
      await showResult(
        context,
        ok: false,
        title: 'Could not refresh',
        detail: friendlyError(e),
      );
    }
  }

  Future<void> _step(
    Future<void> Function() action, {
    required String success,
    required String fail,
  }) async {
    final ok = await runAction<bool>(
      context,
      action: () async {
        await action();
        return true;
      },
      successTitle: success,
      successDetail: (_) => _order?.numberLabelOrBlank ?? '',
      failTitle: fail,
    );
    if (ok == true && mounted) await _reload();
  }

  Future<void> _release() => _step(
    () => widget.repository.release(_order!.id, userId: widget.currentUser.id),
    success: 'Released to workers',
    fail: 'Not released',
  );

  Future<void> _unrelease() => _step(
    () =>
        widget.repository.unrelease(_order!.id, userId: widget.currentUser.id),
    success: 'Release removed',
    fail: 'Release not removed',
  );

  /// D6 Mark paid dialog: full or partial across this customer's open
  /// fakturs oldest first, up to this faktur.
  Future<void> _markPaid() async {
    final order = _order!;
    final due = order.balance;
    final customer = _customer ??
        PosCustomer(
          id: order.customerId,
          name: order.customerName ?? 'Customer',
          createdAt: order.createdAt,
        );
    final done = await showFakturPayDialog(
      context: context,
      repository: widget.repository,
      currentUser: widget.currentUser,
      customer: customer,
      due: due,
      title: 'Mark paid',
      orderId: order.id,
    );
    if (done == true && mounted) await _reload();
  }

  Future<void> _undoPayment(BulkOrderPayment p) async {
    final ok = await confirmAction(
      context,
      title: 'Undo this payment?',
      message:
          '${formatMoney(p.amountMinorUnits)} Br, ${p.bankName ?? (p.isCash ? 'cash' : 'bank')}, '
          'is owed again. No money moves in the Register.',
      confirmLabel: 'Undo payment',
      danger: true,
    );
    if (!ok || !mounted) return;
    await _step(
      () => widget.repository.undoPayment(p.id, userId: widget.currentUser.id),
      success: 'Payment undone',
      fail: 'Payment not undone',
    );
  }

  /// Smallest-unit quantity this saved order already reserves for [productId].
  int _reservedForProduct(String productId) {
    final order = _order;
    if (order == null) return 0;
    var total = 0;
    for (final l in order.lines) {
      if (l.isDeleted || l.productId != productId) continue;
      final qty = BulkOrderMath.activeQty(l);
      if (qty <= 0) continue;
      total += CostMath.smallestQtyMilli(
        billingQtyMilli: qty,
        unitFactorMilli: l.unitFactorMilliunits,
      );
    }
    return total;
  }

  /// Smallest-unit quantity across every draft line for one product.
  int _requestedForProduct(String productId) {
    var total = 0;
    for (final e in _lines) {
      if (e.productId != productId) continue;
      total += CostMath.smallestQtyMilli(
        billingQtyMilli: e.quantityMilli,
        unitFactorMilli: e.unitFactorMilliunits,
      );
    }
    return total;
  }

  /// A line asking for more than the store has (plus what this order
  /// already reserves while editing).
  bool _lineOverStock(_LineEdit e) {
    final product = e.product;
    if (product == null || e.onHandMilli == null) return false;
    final requested = _requestedForProduct(e.productId);
    if (requested <= 0) return false;
    final limit = e.onHandMilli! + _reservedForProduct(e.productId);
    return requested > limit;
  }

  Future<bool> _cancelWithRefund({
    required String orderId,
    Map<String, int>? quantitiesMilliunits,
    required int moneyBack,
    bool allowRest = false,
  }) async {
    Future<void> call([RefundWay? way]) =>
        widget.repository.cancelLines(
      orderId: orderId,
      quantitiesMilliunits: quantitiesMilliunits,
      refundMethod: way?.method,
      refundCashMinor: way?.cashMinor ?? 0,
      bankName: way?.bankName,
      userId: widget.currentUser.id,
    );
    try {
      await call();
      return true;
    } catch (e) {
      final msg = friendlyError(e);
      if (!mounted) return false;
      if (!msg.contains('Refund needed') && !msg.contains('Choose how to give the money back')) {
        await showResult(
          context,
          ok: false,
          title: 'Not cancelled',
          detail: msg,
        );
        return false;
      }
      final way = await askMoneyBack(
        context,
        title: 'Refund needed',
        message: 'This money goes back to the customer.',
        total: moneyBack,
        allowRest: allowRest,
      );
      if (way == null || !mounted) return false;
      try {
        await call(way);
        return true;
      } catch (retryError) {
        if (!mounted) return false;
        await showResult(
          context,
          ok: false,
          title: 'Not cancelled',
          detail: friendlyError(retryError),
        );
        return false;
      }
    }
  }

  Future<void> _cancelOrder() async {
    final order = _order!;
    final ok = await confirmAction(
      context,
      title: 'Cancel this faktur?',
      message: 'Every item not taken yet is cancelled.',
      confirmLabel: 'Cancel faktur',
      danger: true,
    );
    if (!ok || !mounted) return;
    final value = order.lines
        .where((l) => !l.isDeleted)
        .fold<int>(
          0,
          (sum, l) =>
              sum +
              BulkOrderMath.cancelValue(l, BulkOrderMath.untaken(l, order.takes)),
        );
    final done = await _cancelWithRefund(
      orderId: order.id,
      moneyBack: min(value, order.totals.paid),
    );
    if (done && mounted) {
      await showResult(
        context,
        ok: true,
        title: 'Faktur cancelled',
        detail: order.numberLabelOrBlank,
      );
    }
    if (mounted) await _reload();
  }

  Future<void> _cancelLine(BulkOrderLine line) async {
    final order = _order!;
    final untaken = BulkOrderMath.untaken(line, order.takes);
    if (untaken <= 0) return;
    await showTakeQuantitySheet(
      context,
      title: 'Refund what remains',
      unitLabel: line.unitLabel ?? '',
      maxMilli: untaken,
      caption:
          'Up to ${MoneyUtils.milliunitsToString(untaken)} '
          '${line.unitLabel ?? ''} not taken yet',
      confirmLabel: 'Cancel quantity',
      onConfirm: (milli) async {
        final value = BulkOrderMath.cancelValue(line, milli);
        final done = await _cancelWithRefund(
          orderId: order.id,
          quantitiesMilliunits: {line.id: milli},
          // ቀሪ እቃ goods are sold already: their whole value goes back.
          moneyBack: BulkOrderMath.isLeftForPickup(line, order.takes)
              ? value
              : min(value, order.totals.paid),
          allowRest: value <= order.balance,
        );
        if (done && mounted) {
          await showResult(
            context,
            ok: true,
            title: 'Quantity cancelled',
            detail:
                '${line.productNameSnapshot} '
                '${MoneyUtils.milliunitsToString(milli)} ${line.unitLabel ?? ''}',
          );
        }
        return done;
      },
    );
    if (mounted) await _reload();
  }

  // ------------------------------------------------------------- items --
  Future<List<ItemSearchResult<PosInventoryProductMatch>>> _searchItems(
    String query,
  ) async {
    final store = _store;
    final inv = widget.posInventory;
    if (store == null || inv == null) return const [];
    final matches = await inv.searchProducts(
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

  void _addProduct(PosInventoryProductMatch match) {
    final e = _LineEdit()
      ..product = match.product
      ..onHandMilli = match.onHandMilliunits
      ..billedUnitIndex = match.product.unitOptionCount == 1 ? 0 : null
      ..priceIsAuto = true
      ..workersMinor = match.product.unitOptionCount == 1
          ? match.product.workersPriceForUnitIndex(0) : 0;
    final base = _basePriceFor(match.product, 0);
    e.basePriceMinor = base;
    e.qty.text = '';
    e.price.text = e.billedUnitIndex == null ? '' : MoneyUtils.minorUnitsToString(base);
    setState(() => _lines.add(e));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) e.qtyFocus.requestFocus();
    });
  }

  void _setUnit(_LineEdit e, int index) {
    final product = e.product;
    if (product == null) return;
    setState(() {
      e.billedUnitIndex = index;
      e.workersMinor = product.workersPriceForUnitIndex(index);
      final base = _basePriceFor(product, index);
      e.basePriceMinor = base;
      e.priceIsAuto = true;
      e.price.text = MoneyUtils.minorUnitsToString(base);
    });
  }

  void _removeLine(_LineEdit e) {
    setState(() => _lines.remove(e));
    WidgetsBinding.instance.addPostFrameCallback((_) => e.dispose());
  }

  Future<void> _changeStore(String id) async {
    if (id == _store?.id) return;
    if (_lines.isNotEmpty) {
      final ok = await confirmAction(
        context,
        title: 'Change the store?',
        message: 'The items in this order will be removed.',
        confirmLabel: 'Change store',
      );
      if (!ok || !mounted) return;
    }
    setState(() {
      for (final e in _lines) {
        WidgetsBinding.instance.addPostFrameCallback((_) => e.dispose());
      }
      _lines.clear();
      _changeTop = false;
      _store = _stores.firstWhere((s) => s.id == id);
    });
  }

  // -------------------------------------------------------------- build --
  @override
  Widget build(BuildContext context) {
    final order = _order;
    final title = order == null
        ? 'New faktur'
        : order.orderNo == null
        ? 'Faktur'
        : 'Faktur ${order.numberLabel}';
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: title,
        chips: [
          if (order != null) _paymentChip(order),
          if (order != null && order.orderNo == null)
            const StatusChip('Not synced yet'),
        ],
        actions: [
          if (!isPhone(context) &&
              widget.onOpenCustomer != null &&
              (order?.customerName ?? _customer?.name) != null)
            TopBarPill(
              key: const Key('bulk_editor_open_customer'),
              icon: CupertinoIcons.person,
              label: order?.customerName ?? _customer!.name,
              onTap: widget.onOpenCustomer!,
            ),
          if (order != null) ..._orderActions(order),
        ],
      ),
      body: AppBackground(child: _body()),
    );
  }

  List<Widget> _orderActions(BulkOrder order) {
    final fileName = printFileName(
      'Faktur',
      order.numberLabel,
      date: order.createdAt,
    );
    Future<pw.Document> build() async {
      return buildBulkOrderPrint(
        model: BulkOrderPrintModel.fromOrder(
          order,
          customerPhone: _customer?.phone,
          customerNumber: _customer?.numberLabel,
        ),
        header: await loadPrintHeader(),
      );
    }
    return [
      RoundIconButton(
        icon: CupertinoIcons.printer,
        tooltip: 'Print',
        onTap: () => printDocument(context, build, fileName),
      ),
      MoreMenu(
        items: [
          MoreMenuItem(
            label: 'Print',
            onTap: () => printDocument(context, build, fileName),
          ),
          MoreMenuItem(
            label: 'Save as PDF',
            onTap: () => savePdfDocument(context, build, fileName),
          ),
          if (_may('faktur_rest_moved') &&
              order.archivedAt == null &&
              order.isOpen)
            MoreMenuItem(label: order.restMovedAt == null ? 'Rest moved to a new faktur' : 'Undo rest moved', onTap: () async {
              final moved = order.restMovedAt == null;
              final ok = await confirmAction(context, title: 'Rest moved', message: moved
                ? 'The rest of ${order.numberLabel}, ${formatMoney(order.balance)} Br, is on a new faktur now? This faktur will show 0 remaining.'
                : 'Undo rest moved?', confirmLabel: 'Confirm');
              if (ok && mounted) await _step(() => widget.repository.setRestMoved(order.id, moved, userId: widget.currentUser.id), success: 'Updated', fail: 'Not updated');
            }),
          if (_may('faktur_unrelease') &&
              order.isOpen &&
              order.isReleased &&
              order.lines.every(
                (l) => l.isDeleted || BulkOrderMath.taken(l, order.takes) == 0,
              ))
            MoreMenuItem(label: 'Remove release', onTap: _unrelease),
          if (_may('faktur_cancel') && order.isOpen && !_anythingTaken)
            MoreMenuItem(
              label: 'Cancel faktur',
              danger: true,
              onTap: _cancelOrder,
            ),
        ],
      ),
    ];
  }

  Widget _paymentChip(BulkOrder order) {
    final paid = order.totals.paid;
    if (order.balance <= 0) {
      return const StatusChip('Paid', tone: StatusTone.blue);
    }
    // In history what is left is only a note.
    final tone = order.archivedAt == null ? StatusTone.amber : StatusTone.grey;
    return StatusChip(paid > 0 ? 'Part paid' : 'Not paid', tone: tone);
  }

  Widget _body() {
    if (_loading) return const Center(child: CupertinoActivityIndicator());
    if (_loadError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            _loadError!,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: AppDesign.textSecondary,
              fontSize: 14,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        ),
      );
    }
    final order = _order;
    final editable = _canEdit;
    final problem = _saveProblem;
    final canSave = editable && problem == null && (order == null || _dirty);
    final saveLabel = order == null ? 'Create faktur' : 'Save changes';
    final grand = _grandTotal;
    return EditorLayout(
      main: [
        _topCard(editable),
        if (order != null && isPhone(context)) _stepsCard(order),
        _itemsTable(editable),
      ],
      side: [
        _totalsCard(order),
        if (editable && (order == null || _dirty) && !isPhone(context)) ...[
          BusyButton(
            key: const Key('bulk_save'),
            label: saveLabel,
            big: true,
            onPressed: canSave ? () => _save() : null,
          ),
          if (order == null)
            Text(
              'Creating records the sale and reserves the stock.',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: AppDesign.textMuted,
                fontSize: 11.5,
                fontFamily: AppDesign.fontBody,
              ),
            ),
        ],
        if (editable && problem != null && (order == null || _lines.isNotEmpty))
          Text(
            problem,
            style: TextStyle(
              color: AppDesign.amountAmber,
              fontSize: 12,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        if (order != null && !isPhone(context)) _stepsCard(order),
      ],
      phoneSide: [
        if (editable && problem != null && (order == null || _lines.isNotEmpty))
          Text(
            problem,
            style: AppDesign.body(color: AppDesign.amountAmber, fontSize: 13),
          ),
        _totalsCard(order),
      ],
      bottomBar: editable && (order == null || _dirty)
          ? PhoneEntryBar(
              count: _lines.length,
              totalMinorUnits: grand,
              search: _searchFocus,
              child: EditorBottomBar(
                caption: 'Total',
                value: MoneyUtils.formatBr(grand),
                button: BusyButton(
                  label: saveLabel,
                  onPressed: canSave ? () => _save() : null,
                ),
              ),
            )
          : order == null
          ? null
          : PhoneActionBar.of(context, _payAndRelease(order)),
    );
  }

  /// Phone: customer and store are one line until "Change" is pressed.
  bool _changeTop = false;

  Widget _topCard(bool editable) {
    final order = _order;
    final customer = _customer;
    final customerField = Container(
      constraints: const BoxConstraints(minHeight: 46),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: AppDesign.fieldFill,
        borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
        border: Border.all(color: AppDesign.fieldBorder),
      ),
      child: Row(
        children: [
          Container(
            width: 32,
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: AppDesign.accent.withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: Text(
              (customer?.name.trim().isNotEmpty ?? false)
                  ? customer!.name.trim().characters.first.toUpperCase()
                  : '?',
              style: TextStyle(
                color: AppDesign.accent,
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  customer?.name ?? '—',
                  key: const Key('bulk_customer_label'),
                  style: TextStyle(
                    color: AppDesign.textStrong,
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
                if (customer != null)
                  Text(
                    [
                      if (_cityName.trim().isNotEmpty) _cityName.trim(),
                      customer.numberLabel,
                    ].join(' · '),
                    style: TextStyle(
                      color: AppDesign.textMuted,
                      fontSize: 11.5,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                if (_oldOrder)
                  Text(
                    'Old order',
                    style: TextStyle(
                      color: AppDesign.textMuted,
                      fontSize: 11.5,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    final storeField = KitSelect<String>(
      key: const Key('bulk_store_select'),
      value: _store?.id,
      hint: _noStoreHint,
      height: 46,
      options: [for (final s in _stores) KitOption(s.id, s.name)],
      onChanged: _order == null && editable ? _changeStore : null,
    );
    final date = Text(
      order == null
          ? formatDayShort(DateTime.now())
          : formatAddisDateTime(order.createdAt),
      style: TextStyle(
        color: AppDesign.textStrong,
        fontSize: 14,
        fontFamily: AppDesign.fontBody,
      ),
    );
    if (isPhone(context) && customer != null && _store != null && !_changeTop) {
      final left = order?.balance ?? 0;
      return PhoneStats(
        hero: order == null
            ? null
            : PhoneHero(
                label: 'Left to pay',
                value: formatMoney(left < 0 ? 0 : left),
                color: left > 0 ? AppDesign.amountRed : AppDesign.amountGreen,
                sub: 'Paid ${formatMoney(order.totals.paid)} of '
                    '${formatMoney(order.totals.paid + left)}',
              ),
        [
          PhoneRow(
            customer.name,
            titleKey: const Key('bulk_customer_label'),
            sub: [
              if (_cityName.trim().isNotEmpty) _cityName.trim(),
              customer.numberLabel,
              'from ${_store!.name}',
              if (order != null) formatAddisDateTime(order.createdAt),
              if (_oldOrder) 'Old order',
            ].join(' · '),
            leading: Icon(
              CupertinoIcons.person,
              size: 20,
              color: AppDesign.textSecondary,
            ),
            trailing: order == null && editable
                ? TextButton(
                    onPressed: () => setState(() => _changeTop = true),
                    child: const Text('Change'),
                  )
                : null,
            onTap: widget.onOpenCustomer,
          ),
        ],
      );
    }
    return KitCard(
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 560) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const KitLabel('Customer'),
                customerField,
                const SizedBox(height: 12),
                const KitLabel('From store'),
                storeField,
                const SizedBox(height: 12),
                const KitLabel('Date'),
                date,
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
                  children: [const KitLabel('From store'), storeField],
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                flex: 2,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const KitLabel('Date'),
                    SizedBox(
                      height: 46,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: date,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// "4 sent to ቀሪ እቃ", or null when nothing of the line was sent there.
  String? _sentToPickup(_LineEdit e) {
    final original = e.original;
    var sent = 0;
    for (final t in _order?.takes ?? const <BulkOrderTake>[]) {
      if (t.isLater && t.lineId == original?.id) sent += t.quantityMilliunits;
    }
    return sent == 0
        ? null
        : '${MoneyUtils.milliunitsToString(sent)} sent to ቀሪ እቃ';
  }

  /// [withSent] false leaves the ቀሪ እቃ amount out, for a row that shows it
  /// on its own line.
  String _itemSub(_LineEdit e, {bool withSent = true}) {
    final order = _order;
    final original = e.original;
    final parts = <String>[];
    if (e.billedUnitIndex == null) parts.add('Pick the unit of ${e.name} to go on.');
    if (order != null && original != null) {
      final taken = BulkOrderMath.taken(original, order.takes);
      final live = BulkOrderMath.activeQty(original);
      final sent = _sentToPickup(e);
      if (sent != null) {
        if (withSent) parts.add(sent);
      } else if (taken >= live && live > 0) {
        parts.add('Given ✓');
      } else {
        parts.add(
          'Reserved · ${MoneyUtils.milliunitsToString(taken)} of '
          '${MoneyUtils.milliunitsToString(live)} given',
        );
      }
    }
    final product = e.product;
    if ((order == null || original == null) &&
        product != null &&
        e.onHandMilli != null) {
      parts.add(
        _lineOverStock(e)
            ? 'Only ${product.formatStockBreakdown(e.onHandMilli!)} '
                  'in ${_store?.name ?? ''}'
            : '${product.formatStockBreakdown(e.onHandMilli!)} '
                  'in ${_store?.name ?? ''}',
      );
    }
    if (original != null && original.cancelledMilliunits > 0) {
      parts.add(
        '${MoneyUtils.milliunitsToString(original.cancelledMilliunits)} '
        'cancelled',
      );
    }
    return parts.join(' · ');
  }

  bool _lineLocked(_LineEdit e) {
    final order = _order;
    final original = e.original;
    if (order == null || original == null) return false;
    return BulkOrderMath.taken(original, order.takes) > 0;
  }

  List<KitOption<int>> _unitOptions(Product product) => [
    for (var i = 0; i < product.unitOptionCount; i++)
      KitOption(
        i,
        product.unitLabelAt(i),
        sub: formatMoney(product.priceForUnitIndex(i)),
      ),
  ];

  Widget _unitCell(_LineEdit e, bool editable) {
    final product = e.product;
    if (product == null || !editable || _lineLocked(e)) {
      return LineTextCell(e.unitLabel);
    }
    return KitSelect<int>(
      value: e.billedUnitIndex,
      hint: 'Pick unit',
      options: _unitOptions(product),
      onChanged: product.unitOptionCount <= 1 ? null : (i) => _setUnit(e, i),
    );
  }

  Widget _qtyCell(_LineEdit e, bool editable, int index) => KitTextField(
    fieldKey: ValueKey('bulk_qty_$index'),
    controller: e.qty,
    focusNode: e.qtyFocus,
    numeric: true,
    alignRight: true,
    hint: '0',
    enabled: editable,
    onChanged: (_) => setState(() {}),
    onSubmitted: (_) => _searchFocus.requestFocus(),
  );

  Widget _priceCell(_LineEdit e, bool editable, int index) {
    final product = e.product;
    final normal = product?.priceForUnitIndex(e.billedUnitIndex ?? 0) ?? e.original?.listPriceMinorUnits ?? e.unitPriceMinor;
    final hasDiscount = product != null && (product.discountPriceMinorUnits ?? 0) > 0;
    return Container(
      key: ValueKey('bulk_price_$index'),
      constraints: BoxConstraints(minHeight: isPhone(context) ? 42 : 36),
      padding: EdgeInsets.symmetric(horizontal: isPhone(context) ? 6 : 10),
      alignment: Alignment.centerRight,
      decoration: BoxDecoration(
        color: AppDesign.fieldFill,
        borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
        border: Border.all(color: AppDesign.fieldBorder),
      ),
      child: Column(mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end, children: [
          if (_discountOn)
            Text(hasDiscount ? formatMoney(normal) : 'no discount price',
              style: TextStyle(fontSize: 10, color: AppDesign.textMuted,
                decoration: hasDiscount ? TextDecoration.lineThrough : null)),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(e.billedUnitIndex == null ? '–' : formatMoney(e.unitPriceMinor),
              style: TextStyle(color: AppDesign.textSecondary, fontSize: 13, fontFamily: AppDesign.fontBody)),
          ),
        ]),
    );
  }

  Future<void> _changePrice(BulkOrderLine line) async {
    final e = _lines.where((x) => x.original?.id == line.id).firstOrNull;
    if (e == null) return;
    final price = TextEditingController(
      text: MoneyUtils.minorUnitsToString(line.unitPriceMinorUnits),
    );
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final value = MoneyUtils.stringToMinorUnits(price.text.trim());
          return KitDialog(
            title: 'Change price',
            badge: StatusChip(line.productNameSnapshot, tone: StatusTone.blue),
            body: [
              const KitLabel('Unit price'),
              KitTextField(
                fieldKey: const Key('faktur_price_field'),
                controller: price,
                numeric: true,
                hint: '0',
                onChanged: (_) => setLocal(() {}),
              ),
            ],
            actions: [
              BusyButton(
                label: 'Cancel',
                style: BusyButtonStyle.outline,
                onPressed: () async => Navigator.of(ctx).pop(false),
              ),
              BusyButton(
                key: const Key('faktur_price_save'),
                label: 'Save price',
                onPressed: value == null || value <= 0
                    ? null
                    : () async {
                        e.price.text = MoneyUtils.minorUnitsToString(value);
                        e.priceIsAuto = false;
                        if (ctx.mounted) Navigator.of(ctx).pop(true);
                      },
              ),
            ],
          );
        },
      ),
    );
    // No dispose: the window still draws its field while it closes.
    if (saved == true && mounted) {
      await _save();
      if (mounted) await _reload();
    }
  }

  Future<void> _editQuantity(BulkOrderLine line) async {
    final e = _lines.where((x) => x.original?.id == line.id).firstOrNull;
    if (e == null) return;
    final live = line.quantityMilliunits - line.cancelledMilliunits;
    final qty = TextEditingController(text: MoneyUtils.milliunitsToString(live));
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final value = MoneyUtils.stringToMilliunits(qty.text.trim());
          return KitDialog(
            title: 'Edit quantity',
            badge: StatusChip(line.productNameSnapshot, tone: StatusTone.blue),
            body: [
              const KitLabel('Quantity'),
              KitTextField(
                fieldKey: const Key('faktur_qty_field'),
                controller: qty,
                numeric: true,
                hint: '0',
                onChanged: (_) => setLocal(() {}),
              ),
            ],
            actions: [
              BusyButton(
                label: 'Cancel',
                style: BusyButtonStyle.outline,
                onPressed: () async => Navigator.of(ctx).pop(false),
              ),
              BusyButton(
                key: const Key('faktur_qty_save'),
                label: 'Save quantity',
                onPressed: value == null || value <= 0
                    ? null
                    : () async {
                        e.qty.text = MoneyUtils.milliunitsToString(value);
                        if (ctx.mounted) Navigator.of(ctx).pop(true);
                      },
              ),
            ],
          );
        },
      ),
    );
    // No dispose: the window still draws its field while it closes.
    if (saved == true && mounted) {
      await _save();
      if (mounted) await _reload();
    }
  }

  Widget _rowAction(_LineEdit e, bool editable) {
    final order = _order;
    final original = e.original;
    if (order != null && original != null) {
      final untaken = BulkOrderMath.untaken(original, order.takes);
      final items = <MoreMenuItem>[
        if (_may('faktur_price') && order.isOpen && order.archivedAt == null)
          MoreMenuItem(
            label: 'Change price',
            onTap: () => _changePrice(original),
          ),
        if (_may('give_undo') &&
            order.isOpen &&
            order.archivedAt == null &&
            BulkOrderMath.taken(original, order.takes) > 0)
          MoreMenuItem(label: 'Undo give', onTap: () => _undoGive(original)),
        if (order.isOpen && untaken > 0 &&
            ((_may('faktur_cancel') && order.archivedAt == null) ||
             (BulkOrderMath.isLeftForPickup(original, order.takes) &&
              (_may('pickup_refund') ||
                  widget.currentUser.mayAsk('pickup_refund') ||
                  // as the server: a Faktur page without its own entry
                  (widget.currentUser.can('bulk_orders') &&
                      !widget.currentUser.permissions.any(
                        (p) => p.startsWith('pickup_refund:'),
                      ))))))
          MoreMenuItem(
            label: 'Cancel untaken…',
            danger: true,
            onTap: () => _cancelLine(original),
          ),
        if (order.isOpen && !order.isReleased && _canEdit)
          MoreMenuItem(
            label: 'Edit quantity',
            onTap: () => _editQuantity(original),
          ),
      ];
      if (items.isEmpty) return const SizedBox(width: 34);
      return MoreMenu(items: items);
    }
    return RemoveRowButton(
      tooltip: 'Remove ${e.name}',
      onTap: editable ? () => _removeLine(e) : null,
    );
  }

  Widget _itemsTable(bool editable) {
    final search = editable
        ? ItemSearchRow<PosInventoryProductMatch>(
            key: ValueKey('bulk_search_${_store?.id}'),
            focusNode: _searchFocus,
            enabled: _store != null && widget.posInventory != null,
            disabledHint: _noStoreHint,
            search: _searchItems,
            onPicked: _addProduct,
          )
        : null;
    if (isPhone(context)) {
      return PhoneLines(
        lines: [
          for (var i = 0; i < _lines.length; i++)
            _compactLine(_lines[i], i, editable),
        ],
        search: search,
      );
    }
    return LinesTable(
      rowCount: _lines.length,
      emptyText: editable ? '' : 'No items',
      lastRow: search,
      columns: const [
        LinesTableColumn('Item', flex: 5),
        LinesTableColumn('Unit', width: 118),
        LinesTableColumn('Qty', width: 90, align: TextAlign.right),
        LinesTableColumn('Unit price', width: 120, align: TextAlign.right),
        LinesTableColumn('Total', flex: 3, align: TextAlign.right),
        LinesTableColumn('', width: 36),
      ],
      cells: (i) {
        final e = _lines[i];
        final rowEditable = editable;
        return [
          LineItemCell(
            e.name,
            sub: _itemSub(e),
            subColor: _lineOverStock(e) || _sentToPickup(e) != null
                ? AppDesign.amountRed
                : null,
          ),
          _unitCell(e, rowEditable),
          _qtyCell(e, rowEditable, i),
          _priceCell(e, rowEditable, i),
          LineAmountCell(
            e.billedUnitIndex == null ? '–' : formatMoney(e.lineTotalMinor),
            key: ValueKey('bulk_row_total_$i'),
          ),
          _rowAction(e, editable),
        ];
      },
      phoneRow: (i) {
        final e = _lines[i];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: LineItemCell(
                    '${i + 1}. ${e.name}',
                    sub: _itemSub(e),
                    subColor: _lineOverStock(e) || _sentToPickup(e) != null
                        ? AppDesign.amountRed
                        : null,
                  ),
                ),
                LineAmountCell(
                  e.billedUnitIndex == null ? '–' : formatMoney(e.lineTotalMinor),
                  key: ValueKey('bulk_row_total_$i'),
                ),
                const SizedBox(width: 6),
                _rowAction(e, editable),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (editable)
                  QtyStepper(
                    controller: e.qty,
                    hint: '0',
                    onChanged: (_) => setState(() {}),
                  )
                else
                  LineTextCell(
                    '${MoneyUtils.milliunitsToString(e.quantityMilli)} '
                    '${e.unitLabel}',
                  ),
                SizedBox(width: 110, child: _unitCell(e, editable)),
                SizedBox(width: 120, child: _priceCell(e, editable, i)),
              ],
            ),
          ],
        );
      },
    );
  }

  /// Phone: a saved line keeps its own menu (change price, cancel untaken...).
  Widget _compactLine(_LineEdit e, int i, bool editable) {
    final noUnit = e.billedUnitIndex == null;
    final over = _lineOverStock(e);
    final saved = _order != null && e.original != null;
    final info = _itemSub(e);
    final sent = _sentToPickup(e);
    return PhoneLine(
      key: ObjectKey(e),
      number: i + 1,
      name: e.name,
      detail: saved ? _itemSub(e, withSent: false) : '',
      note: sent,
      stock: saved || noUnit ? '' : info,
      warning: saved
          ? null
          : noUnit
          ? 'Pick the unit of ${e.name} to go on.'
          : over
          ? info
          : e.qty.text.trim().isEmpty
          ? 'Enter a quantity'
          : null,
      color: over ? AppDesign.amountRed : null,
      choices: noUnit && e.product != null ? _unitOptions(e.product!) : const [],
      onChoose: (unit) => _setUnit(e, unit),
      unit: _unitCell(e, editable),
      qty: _qtyCell(e, editable, i),
      price: _priceCell(e, editable, i),
      total: noUnit ? '–' : formatMoney(e.lineTotalMinor),
      totalKey: ValueKey('bulk_row_total_$i'),
      trailing: _rowAction(e, editable),
    );
  }

  Widget _totalsCard(BulkOrder? order) {
    final items = _itemsTotal;
    final workers = _workersTotal;
    final breakdown = _workersBreakdown;
    final totals = order?.totals;
    final front = MoneyUtils.stringToMinorUnits(_front.text) ?? 0;
    final grand = items + workers + front;
    final ids = {for (final p in order?.payments ?? const []) p.id};
    final left = totals == null || !_dirty
        ? totals?.balance ?? 0
        : grand - totals.paid;
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SummaryRow('Items total', formatMoney(items)),
          SummaryRow("Workers' price", formatMoney(workers)),
          if (breakdown.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                breakdown,
                style: TextStyle(
                  color: AppDesign.textMuted,
                  fontSize: 11.5,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
            ),
          if (_discountOn) const SummaryRow('Discount', 'On'),
          const KitLabel('የፊት ቀሪ'),
          if (_order == null)
            for (final prior in _customerOrders.where((o) => !o.isCancelled && o.archivedAt == null && o.balance > 0).take(1))
              Text('${prior.numberLabel} still has ${MoneyUtils.formatBr(prior.balance)} unpaid', style: const TextStyle(fontSize: 12)),
          KitTextField(controller: _front, hint: 'የፊት ቀሪ', numeric: true,
            bright: true,
            onChanged: (_) => setState(() {}), enabled: _canEdit),
          if (_front.text.trim().isNotEmpty &&
              MoneyUtils.stringToMinorUnits(_front.text) == null)
            const Text('የፊት ቀሪ must be a non-negative amount.'),
          SummaryRow('የፊት ቀሪ', formatMoney(front)),
          const KitDivider(),
          SummaryRow(
            'Total',
            MoneyUtils.formatBr(grand),
            big: true,
            tone: SummaryTone.green,
          ),
          if (order != null && totals != null) ...[
            SummaryRow('Paid', formatMoney(totals.paid)),
            for (final p in order.payments)
              if (p.isRefund)
                SummaryRow(
                  'Money back, ${p.bankName ?? (p.isCash ? 'cash' : 'bank')}',
                  formatMoney(p.amountMinorUnits),
                )
              else if (p.isPayment &&
                  !ids.contains(BulkOrderPayment.undoId(p.id)))
                Row(
                  children: [
                    Expanded(
                      child: SummaryRow(
                        '${formatAddisDateTime(p.createdAt)}, '
                        '${p.bankName ?? (p.isCash ? 'cash' : 'bank')}',
                        formatMoney(p.amountMinorUnits),
                      ),
                    ),
                    if (_may('faktur_undo_paid') &&
                        order.restMovedAt == null &&
                        p.amountMinorUnits <= totals.paid)
                      IconButton(
                        key: Key('undo_payment_${p.id}'),
                        tooltip: 'Undo payment',
                        icon: const Icon(
                          CupertinoIcons.arrow_uturn_left,
                          size: 18,
                        ),
                        onPressed: _dirty && order.archivedAt == null
                            ? null
                            : () => _undoPayment(p),
                      ),
                  ],
                ),
            SummaryRow(
              'Left to pay',
              formatMoney(left < 0 ? 0 : left),
              bold: true,
              tone: left > 0
                  ? SummaryTone.amber
                  : SummaryTone.normal,
            ),
          ],
        ],
      ),
    );
  }

  /// "Mark paid" and "Release": in the steps card on a computer, at the
  /// bottom of the page on a phone. Money left on a faktur in history is a
  /// note, so nothing is paid there.
  List<Widget> _payAndRelease(BulkOrder order) => [
    if (order.isOpen) ...[
      if (order.balance > 0 && order.archivedAt == null && _may('faktur_paid'))
        BusyButton(
          key: const Key('bulk_step_paid'),
          label: 'Mark paid',
          style: BusyButtonStyle.outline,
          onPressed: _dirty ? null : _markPaid,
        ),
      if (!order.isReleased &&
          order.archivedAt == null &&
          _may('faktur_release'))
        BusyButton(
          key: const Key('bulk_step_release'),
          label: 'Release',
          style: BusyButtonStyle.blue,
          onPressed: _dirty ? null : _release,
        ),
    ],
  ];

  Widget _stepsCard(BulkOrder order) {
    final live = order.lines
        .where((l) => !l.isDeleted && BulkOrderMath.activeQty(l) > 0)
        .toList();
    final givenCount = live
        .where(
          (l) =>
              BulkOrderMath.activeQty(l) > 0 &&
              BulkOrderMath.taken(l, order.takes) >=
                  BulkOrderMath.activeQty(l),
        )
        .length;
    final finished = order.step == BulkOrderStep.finished;
    String time(DateTime t) => formatAddisTime(t);
    final steps = <_Step>[
      _Step(
        'Created',
        done: true,
        note: 'Sale recorded · stock reserved · ${time(order.createdAt)}',
      ),
      _Step(
        'Released',
        done: order.isReleased,
        note: 'Owner lets the warehouse give',
      ),
      _Step(
        'Loading',
        done: finished,
        note: '$givenCount of ${live.length} items given',
      ),
      _Step(
        'Finished',
        done: finished,
        note: 'All given, or the rest sent to ቀሪ እቃ in Warehouse',
      ),
    ];
    final next = steps.indexWhere((s) => !s.done);
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const KitCardTitle('Steps'),
          const SizedBox(height: 6),
          if (order.restMovedAt != null) const StatusChip('Rest moved'),
          if (order.isCancelled)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: StatusChip('Cancelled', tone: StatusTone.red),
            ),
          if (isPhone(context))
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final (i, step) in steps.indexed)
                  Expanded(
                    child: Column(
                      children: [
                        Icon(
                          step.done
                              ? CupertinoIcons.checkmark_circle_fill
                              : !order.isCancelled && i == next
                              ? CupertinoIcons.largecircle_fill_circle
                              : CupertinoIcons.circle,
                          size: 26,
                          color: step.done
                              ? AppDesign.amountGreen
                              : !order.isCancelled && i == next
                              ? AppDesign.blue
                              : AppDesign.textMuted,
                        ),
                        const SizedBox(height: 4),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            step.label,
                            style: AppDesign.body(
                              color: step.done || i == next
                                  ? AppDesign.textStrong
                                  : AppDesign.textMuted,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            )
          else
          for (var i = 0; i < steps.length; i++)
            _StepRow(
              step: steps[i],
              current: !order.isCancelled && i == next,
              last: i == steps.length - 1,
            ),
          if (order.isOpen) ...[
            const SizedBox(height: 10),
            if (order.archivedAt == null &&
                _may('faktur_archive')) ...[
              BusyButton(
                label: 'Save to history',
                style: BusyButtonStyle.outline,
                onPressed: !finished || _dirty ? null : () => _step(
                  () => widget.repository.archive(order.id, userId: widget.currentUser.id),
                  success: 'Saved to history', fail: 'Not saved to history'),
              ),
            ],
            if (!isPhone(context))
              Row(
                children: [
                  for (final (i, button) in _payAndRelease(order).indexed) ...[
                    if (i > 0) const SizedBox(width: 8),
                    Expanded(child: button),
                  ],
                ],
              ),
          ],
        ],
      ),
    );
  }
}

class _Step {
  final String label;
  final bool done;
  final String note;

  const _Step(this.label, {required this.done, this.note = ''});
}

class _StepRow extends StatelessWidget {
  final _Step step;
  final bool current;
  final bool last;

  const _StepRow({
    required this.step,
    required this.current,
    required this.last,
  });

  @override
  Widget build(BuildContext context) {
    final color = step.done
        ? AppDesign.amountGreen
        : current
        ? AppDesign.blue
        : AppDesign.textMuted;
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 26,
            child: Column(
              children: [
                Container(
                  width: 22,
                  height: 22,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: step.done ? color : Colors.transparent,
                    shape: BoxShape.circle,
                    border: Border.all(color: color, width: 2),
                  ),
                  child: step.done
                      ? const Icon(
                          CupertinoIcons.checkmark,
                          size: 13,
                          color: Colors.white,
                        )
                      : null,
                ),
                if (!last)
                  Expanded(
                    child: Container(
                      width: 2,
                      margin: const EdgeInsets.symmetric(vertical: 2),
                      color: step.done
                          ? AppDesign.amountGreen.withValues(alpha: 0.5)
                          : AppDesign.hairline,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(bottom: last ? 0 : 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    step.label,
                    style: TextStyle(
                      color: step.done || current
                          ? AppDesign.textStrong
                          : AppDesign.textMuted,
                      fontSize: 13.5,
                      fontWeight: current || step.done
                          ? FontWeight.w700
                          : FontWeight.w500,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                  if (step.note.isNotEmpty)
                    Text(
                      step.note,
                      style: TextStyle(
                        color: AppDesign.textMuted,
                        fontSize: 11.5,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

extension on BulkOrder {
  /// The order number for messages, never the provisional id label.
  String get numberLabelOrBlank => orderNo == null ? '' : numberLabel;
}
