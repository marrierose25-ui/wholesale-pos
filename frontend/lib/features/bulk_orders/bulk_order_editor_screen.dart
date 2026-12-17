import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:uuid/uuid.dart';

import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/templates/bulk_order_print.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../credit/customer_picker.dart';
import '../purchasing/purchasing_common.dart';
import '../warehouse/warehouse_shared.dart';
import 'package:wholesale_pos_app/core/feedback/friendly_error.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// F2 bulk order editor/detail. Excel layout: customer + store on top, then
/// Qty | Item | Unit price | Total | Workers' price | ✓ rows, then the
/// totals footer. Owners get the Check / Release / Paid / Cancel bar;
/// `bulk_orders_take` staff tick released rows; everyone else reads.
class BulkOrderEditorScreen extends StatefulWidget {
  final BulkOrderRepository repository;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? posInventory;
  final User currentUser;

  /// Null creates a new order; otherwise loads [order] by id.
  final BulkOrder? order;

  const BulkOrderEditorScreen({
    super.key,
    required this.repository,
    required this.currentUser,
    this.creditRepository,
    this.posInventory,
    this.order,
  });

  @override
  State<BulkOrderEditorScreen> createState() => _BulkOrderEditorScreenState();
}

class _LineEdit {
  BulkOrderLine? original;
  Product? product;
  int billedUnitIndex = 0;
  final TextEditingController qty = TextEditingController();
  final TextEditingController price = TextEditingController();
  final TextEditingController workers = TextEditingController();

  _LineEdit();

  void dispose() {
    qty.dispose();
    price.dispose();
    workers.dispose();
  }

  int get unitFactorMilliunits =>
      product?.unitFactorMilliunitsAt(billedUnitIndex) ?? 1000;

  String get unitLabel =>
      product == null ? '' : product!.unitLabelAt(billedUnitIndex);

  int get quantityMilli => MoneyUtils.stringToMilliunits(qty.text) ?? 0;

  int get unitPriceMinor =>
      MoneyUtils.stringToMinorUnits(price.text) ?? 0;

  int get workersPriceMinor =>
      MoneyUtils.stringToMinorUnits(workers.text) ?? 0;

  int get lineTotalMinor {
    final milli = quantityMilli;
    if (milli <= 0 || product == null) return 0;
    return MoneyUtils.tryLineTotalMinorUnits(unitPriceMinor, milli) ?? 0;
  }
}

class _BulkOrderEditorScreenState extends State<BulkOrderEditorScreen> {
  static const _uuid = Uuid();

  BulkOrder? _order;
  final List<_LineEdit> _lines = [];
  PosCustomer? _customer;
  PosSellableStore? _store;
  List<PosCustomer> _customers = const [];
  List<PosSellableStore> _stores = const [];
  bool _loading = true;
  bool _busy = false;
  String? _error;

  bool get _isOwner => widget.currentUser.role == 'OWNER';
  bool get _canEnter => widget.currentUser.can('bulk_orders');
  bool get _canTake =>
      _isOwner || widget.currentUser.can('bulk_orders_take');

  bool get _anythingTaken {
    final o = _order;
    if (o == null) return false;
    return o.lines.any(
      (l) => !l.isDeleted && BulkOrderMath.taken(l, o.takes) > 0,
    );
  }

  /// Creator edits while unchecked; after CHECK only the owner edits.
  bool get _canEdit {
    final o = _order;
    if (o == null) return _canEnter; // new order
    if (_isOwner) return true;
    if (o.createdBy != widget.currentUser.id) return false;
    return !o.isChecked;
  }

  @override
  void initState() {
    super.initState();
    _order = widget.order;
    _initAsync();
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
        _order = await widget.repository.get(existing.id);
        _hydrateLines(_order!);
        _customer = _customers
            .where((c) => c.id == _order!.customerId)
            .firstOrNull;
        _store = _stores
            .where((s) => s.id == _order!.storeId)
            .firstOrNull;
      } else {
        _lines.add(_LineEdit());
        _customer = _preferredCustomer();
        _store = _stores.isEmpty ? null : _stores.first;
      }
    } catch (e) {
      _error = friendlyError(e);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  PosCustomer? _preferredCustomer() {
    for (final c in _customers) {
      if (c.name == 'Walk-in Customer') return c;
    }
    return _customers.isEmpty ? null : _customers.first;
  }

  void _hydrateLines(BulkOrder order) {
    for (final e in _lines) {
      e.dispose();
    }
    _lines.clear();
    final sorted = [...order.lines]
      ..sort((a, b) => a.lineNo.compareTo(b.lineNo));
    for (final line in sorted) {
      if (line.isDeleted) continue;
      final e = _LineEdit()..original = line;
      e.qty.text = MoneyUtils.milliunitsToString(
        line.quantityMilliunits - line.cancelledMilliunits,
      );
      e.price.text = MoneyUtils.minorUnitsToString(
        line.unitPriceMinorUnits,
      );
      e.workers.text = MoneyUtils.minorUnitsToString(
        line.workersPriceMinorUnits,
      );
      _lines.add(e);
    }
    if (_lines.isEmpty) _lines.add(_LineEdit());
  }

  // ------------------------------------------------------------ totals --
  BulkOrder _draftOrder() {
    final now = DateTime.now();
    final base = _order;
    return BulkOrder(
      id: base?.id ?? _uuid.v4(),
      orderNo: base?.orderNo,
      customerId: _customer?.id ?? '',
      storeId: _store?.id ?? '',
      status: base?.status ?? 'OPEN',
      note: base?.note,
      createdBy: base?.createdBy ?? widget.currentUser.id,
      createdAt: base?.createdAt ?? now,
      updatedAt: now,
      checkedAt: base?.checkedAt,
      checkedBy: base?.checkedBy,
      releasedAt: base?.releasedAt,
      releasedBy: base?.releasedBy,
      cancelledAt: base?.cancelledAt,
      cancelledBy: base?.cancelledBy,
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
      final product = e.product;
      final original = e.original;
      final qtyMilli = e.quantityMilli;
      if (product == null && original == null) continue;
      if (qtyMilli <= 0) continue;
      no++;
      out.add(
        BulkOrderLine(
          id: original?.id ?? _uuid.v4(),
          orderId: orderId,
          lineNo: no,
          productId: product?.id ?? original!.productId,
          productNameSnapshot:
              product?.name ?? original!.productNameSnapshot,
          unitLabel: e.unitLabel.isEmpty ? null : e.unitLabel,
          unitFactorMilliunits: e.unitFactorMilliunits,
          quantityMilliunits: qtyMilli,
          listPriceMinorUnits: original?.listPriceMinorUnits ??
              product?.priceForUnitIndex(e.billedUnitIndex) ??
              0,
          unitPriceMinorUnits: e.unitPriceMinor,
          workersPriceMinorUnits: e.workersPriceMinor,
          unitCostMm: original?.unitCostMm,
          cancelledMilliunits: original?.cancelledMilliunits ?? 0,
          createdAt: original?.createdAt ?? now,
          updatedAt: now,
          deletedAt: original?.deletedAt,
        ),
      );
    }
    // Soft-delete live lines the editor dropped, with their tombstones.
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

  BulkOrderTotals get _totals => BulkOrderMath.totals(_draftOrder());

  // ------------------------------------------------------------ save -----
  Future<void> _save({String? refundMethod}) async {
    final order = _draftOrder();
    if (_customer == null || _store == null) {
      setState(() => _error = 'Pick a customer and a store.');
      return;
    }
    if (order.lines.where((l) => !l.isDeleted).isEmpty) {
      setState(() => _error = 'Add at least one line.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.repository.save(
        order: order,
        userId: widget.currentUser.id,
        refundMethod: refundMethod,
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      final msg = friendlyError(e);
      if (refundMethod == null && msg.contains('Refund needed')) {
        setState(() => _busy = false);
        await _askRefundMethod(msg);
        return;
      }
      setState(() {
        _busy = false;
        _error = msg;
      });
    }
  }

  Future<void> _askRefundMethod(String message) async {
    final method = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Refund needed'),
        content: Text('$message\n\nPay the refund from:'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('BANK'),
            child: const Text('Bank'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop('CASH'),
            child: const Text('Cash'),
          ),
        ],
      ),
    );
    if (method == null || !mounted) return;
    await _save(refundMethod: method);
  }

  // ------------------------------------------------------- owner actions --
  Future<void> _reload() async {
    final id = _order?.id;
    if (id == null) return;
    final fresh = await widget.repository.get(id);
    setState(() {
      _order = fresh;
      _hydrateLines(fresh);
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      await _reload();
    } catch (e) {
      if (mounted) setState(() => _error = friendlyError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _check() => _run(
    () => widget.repository.check(
      _order!.id,
      userId: widget.currentUser.id,
    ),
  );

  Future<void> _uncheck() => _run(
    () => widget.repository.uncheck(
      _order!.id,
      userId: widget.currentUser.id,
    ),
  );

  Future<void> _toggleRelease() {
    final released = _order!.isReleased;
    return _run(
      () => released
          ? widget.repository.unrelease(
              _order!.id,
              userId: widget.currentUser.id,
            )
          : widget.repository.release(
              _order!.id,
              userId: widget.currentUser.id,
            ),
    );
  }

  Future<void> _pay() async {
    final order = _order!;
    final cash = TextEditingController();
    final bank = TextEditingController();
    final totals = order.totals;
    final paid = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Record payment'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Balance ${MoneyUtils.formatBr(totals.itemsBalance + totals.workersBalance)}',
            ),
            const SizedBox(height: 8),
            TextField(
              controller: cash,
              keyboardType: TextInputType.number,
              decoration: purchasingInputDecoration('Cash'),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: bank,
              keyboardType: TextInputType.number,
              decoration: purchasingInputDecoration('Bank'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    final cashMinor =
        MoneyUtils.stringToMinorUnits(cash.text) ?? 0;
    final bankMinor =
        MoneyUtils.stringToMinorUnits(bank.text) ?? 0;
    cash.dispose();
    bank.dispose();
    if (paid != true || cashMinor + bankMinor <= 0 || !mounted) return;

    // Warn — never block — when untaken goods exceed the store's shelf.
    final short = await _stockShortfalls(order);
    if (short.isNotEmpty && mounted) {
      final continueAnyway = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Stock is short'),
          content: Text(
            'Untaken quantity exceeds what is on hand:\n\n'
            '${short.join('\n')}\n\nRecord the payment anyway?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Continue'),
            ),
          ],
        ),
      );
      if (continueAnyway != true || !mounted) return;
    }
    await _run(
      () => widget.repository.pay(
        orderId: order.id,
        cashMinorUnits: cashMinor,
        bankMinorUnits: bankMinor,
        userId: widget.currentUser.id,
      ),
    );
  }

  Future<List<String>> _stockShortfalls(BulkOrder order) async {
    final inv = widget.posInventory;
    if (inv == null) return const [];
    final out = <String>[];
    for (final line in order.lines) {
      if (line.isDeleted) continue;
      final untaken = BulkOrderMath.untaken(line, order.takes);
      if (untaken <= 0) continue;
      final smallest = BulkOrderMath.smallestQtyMilli(line, untaken);
      try {
        final matches = await inv.searchProducts(
          storeId: order.storeId,
          query: line.productNameSnapshot,
          limit: 5,
        );
        PosInventoryProductMatch? match;
        for (final m in matches) {
          if (m.product.id == line.productId) {
            match = m;
            break;
          }
        }
        if (match != null && match.onHandMilliunits < smallest) {
          out.add(
            '${line.productNameSnapshot}: needs '
            '${MoneyUtils.milliunitsToString(smallest)} '
            '${match.product.stockUnit}, has '
            '${MoneyUtils.milliunitsToString(match.onHandMilliunits)}',
          );
        }
      } catch (_) {
        // A failed stock lookup never blocks the payment warning.
      }
    }
    return out;
  }

  Future<void> _cancelOrder() async {
    final order = _order!;
    final needed = BulkOrderMath.refundNeeded(order.totals);
    final refund = needed.itemsRefund + needed.workersRefund;
    String? method;
    if (refund > 0) {
      method = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Cancel bulk order'),
          content: Text(
            'A refund of ${MoneyUtils.formatBr(refund)} is owed. '
            'Pay it from:',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Back'),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('BANK'),
              child: const Text('Bank'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop('CASH'),
              child: const Text('Cash'),
            ),
          ],
        ),
      );
      if (method == null || !mounted) return;
    } else {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Cancel bulk order'),
          content: const Text('Cancel every untaken line?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Back'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Cancel order'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    await _run(
      () => widget.repository.cancelLines(
        orderId: order.id,
        refundMethod: method,
        userId: widget.currentUser.id,
      ),
    );
  }

  Future<void> _cancelLine(BulkOrderLine line) async {
    final order = _order!;
    final untaken = BulkOrderMath.untaken(line, order.takes);
    if (untaken <= 0) return;
    final qty = TextEditingController(
      text: MoneyUtils.milliunitsToString(untaken),
    );
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Cancel ${line.productNameSnapshot}'),
        content: TextField(
          controller: qty,
          keyboardType: TextInputType.number,
          decoration: purchasingInputDecoration('Quantity'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Back'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Cancel line'),
          ),
        ],
      ),
    );
    final milli = MoneyUtils.stringToMilliunits(qty.text) ?? 0;
    // The dialog's TextField still listens during the pop animation; defer
    // the dispose past the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => qty.dispose());
    if (ok != true || milli <= 0 || !mounted) return;
    final needed = BulkOrderMath.refundNeeded(order.totals);
    var method = '';
    if (needed.itemsRefund + needed.workersRefund > 0) {
      method = await showDialog<String>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('Refund needed'),
              content: const Text('Pay the refund from:'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('Back'),
                ),
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop('BANK'),
                  child: const Text('Bank'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(ctx).pop('CASH'),
                  child: const Text('Cash'),
                ),
              ],
            ),
          ) ??
          '';
      if (method.isEmpty || !mounted) return;
    }
    await _run(
      () => widget.repository.cancelLines(
        orderId: order.id,
        quantitiesMilliunits: {line.id: milli},
        refundMethod: method.isEmpty ? null : method,
        userId: widget.currentUser.id,
      ),
    );
  }

  Future<void> _takeOrUntake(BulkOrderLine line, {required bool untake}) async {
    final order = _order!;
    final available = untake
        ? BulkOrderMath.taken(line, order.takes)
        : BulkOrderMath.untaken(line, order.takes);
    if (available <= 0) return;
    final qty = TextEditingController(
      text: MoneyUtils.milliunitsToString(available),
    );
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          '${untake ? 'Return' : 'Take'} ${line.productNameSnapshot}',
        ),
        content: TextField(
          controller: qty,
          keyboardType: TextInputType.number,
          decoration: purchasingInputDecoration('Quantity'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Back'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(untake ? 'Return' : 'Take'),
          ),
        ],
      ),
    );
    final milli = MoneyUtils.stringToMilliunits(qty.text) ?? 0;
    // The dialog's TextField still listens during the pop animation; defer
    // the dispose past the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => qty.dispose());
    if (ok != true || milli <= 0 || !mounted) return;
    await _run(
      () => untake
          ? widget.repository.untake(
              lineId: line.id,
              quantityMilliunits: milli,
              userId: widget.currentUser.id,
            )
          : widget.repository.take(
              lineId: line.id,
              quantityMilliunits: milli,
              userId: widget.currentUser.id,
            ),
    );
  }

  // ------------------------------------------------------------- pickers --
  Future<void> _pickCustomer(BuildContext anchor) async {
    final credit = widget.creditRepository;
    if (credit == null) return;
    final picked = await pickPosCustomer(
      anchor,
      credit: credit,
      customers: _customers,
      selected: _customer,
    );
    if (picked == null || !mounted) return;
    setState(() {
      _customer = picked;
      if (!_customers.any((c) => c.id == picked.id)) {
        _customers = [..._customers, picked];
      }
    });
  }

  Future<void> _pickStore() async {
    final store = await showAnchoredPanel<PosSellableStore>(
      context: context,
      panelBuilder: (ctx, close) => AnchoredOptionsPanel<PosSellableStore>(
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
    if (store == null || !mounted) return;
    setState(() => _store = store);
  }

  Future<void> _pickProduct(_LineEdit row, BuildContext anchor) async {
    final inv = widget.posInventory;
    final store = _store;
    if (inv == null || store == null) return;
    final query = TextEditingController();
    List<PosInventoryProductMatch> matches = const [];
    final picked = await showDialog<PosInventoryProductMatch>(
      context: anchor,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('Item'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: query,
                  autofocus: true,
                  decoration: purchasingInputDecoration('Search item'),
                  onChanged: (q) async {
                    final found = await inv.searchProducts(
                      storeId: store.id,
                      query: q,
                      limit: 20,
                    );
                    if (ctx.mounted) {
                      setDialogState(() => matches = found);
                    }
                  },
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 280,
                  child: ListView(
                    children: [
                      for (final m in matches)
                        ListTile(
                          dense: true,
                          title: Text(m.product.name),
                          subtitle: Text(
                            '${m.product.stockUnit} · '
                            '${MoneyUtils.formatBr(m.product.sellingPriceMinorUnits)}',
                          ),
                          onTap: () => Navigator.of(ctx).pop(m),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
          ],
        ),
      ),
    );
    query.dispose();
    if (picked == null || !mounted) return;
    setState(() {
      row.product = picked.product;
      row.billedUnitIndex = 0;
      row.price.text = MoneyUtils.minorUnitsToString(
        picked.product.priceForUnitIndex(0),
      );
    });
  }

  Future<void> _pickUnit(_LineEdit row, BuildContext anchor) async {
    final product = row.product;
    if (product == null || product.unitOptionCount <= 1) return;
    final selected = await showAnchoredPanel<int>(
      context: anchor,
      width: 240,
      panelBuilder: (ctx, close) => AnchoredOptionsPanel<int>(
        options: [
          for (var i = 0; i < product.unitOptionCount; i++)
            AnchoredOption(
              value: i,
              title: product.unitLabelAt(i),
              subtitle: MoneyUtils.formatBr(
                product.priceForUnitIndex(i),
              ),
              selected: row.billedUnitIndex == i,
            ),
        ],
        close: close,
      ),
    );
    if (selected == null || !mounted) return;
    setState(() {
      row.billedUnitIndex = selected;
      row.price.text = MoneyUtils.minorUnitsToString(
        product.priceForUnitIndex(selected),
      );
    });
  }

  // -------------------------------------------------------------- build --
  @override
  void dispose() {
    for (final e in _lines) {
      e.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(
        body: Center(child: CupertinoActivityIndicator()),
      );
    }
    final order = _order;
    final totals = _totals;
    final editable = _canEdit && order?.isOpen != false;
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppTopBar(
        title: order == null ? 'New bulk order' : order.numberLabel,
        actions: [
          if (order != null)
            PrintActions(
              fileName: printFileName(
                'BulkOrder',
                order.numberLabel,
                date: order.createdAt,
              ),
              buildDocument: () async => buildBulkOrderPrint(
                model: BulkOrderPrintModel.fromOrder(order),
                header: await loadPrintHeader(),
              ),
            ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _header(order),
                const SizedBox(height: 12),
                if (_isOwner && order != null) _ownerBar(order),
                const SizedBox(height: 12),
                _linesTable(order, editable),
                const SizedBox(height: 12),
                _totalsCard(totals, order),
                if (order != null) ...[
                  const SizedBox(height: 12),
                  _paymentsCard(order),
                ],
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      _error!,
                      style: const TextStyle(color: AppDesign.danger),
                    ),
                  ),
              ],
            ),
          ),
          if (editable || order == null)
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: FilledButton(
                  onPressed: _busy ? null : _save,
                  child: Text(order == null ? 'Create bulk order' : 'Save'),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _header(BulkOrder? order) {
    return SectionCard(
      title: 'Order',
      child: Column(
        children: [
          Builder(
            builder: (anchor) => CustomerPickerField(
              customer: _customer,
              hint: _customers.isEmpty
                  ? 'Customer directory unavailable'
                  : 'Select customer',
              onTap: _canEdit || order == null
                  ? () => _pickCustomer(anchor)
                  : null,
            ),
          ),
          const SizedBox(height: 10),
          InkWell(
            onTap: (_canEdit || order == null) &&
                    !_anythingTaken &&
                    _stores.isNotEmpty
                ? _pickStore
                : null,
            borderRadius: BorderRadius.circular(AppDesign.radiusCard),
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: 14,
                vertical: 12,
              ),
              decoration: BoxDecoration(
                color: AppDesign.cardSoft,
                borderRadius: BorderRadius.circular(AppDesign.radiusCard),
                border: Border.all(color: AppDesign.stroke),
              ),
              child: Row(
                children: [
                  Icon(
                    CupertinoIcons.cube_box,
                    size: 18,
                    color: AppDesign.textLo,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _store?.name ?? 'Select store',
                      style: TextStyle(
                        color: _store == null
                            ? AppDesign.warning
                            : AppDesign.textHi,
                        fontSize: 14,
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
          if (order != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${order.numberLabel} · '
                      '${formatPicklistDate(order.createdAt)}',
                      style: TextStyle(color: AppDesign.textLo, fontSize: 12),
                    ),
                  ),
                  if (order.isChecked)
                    Flexible(
                      child: Text(
                        'Checked ${formatPicklistDate(order.checkedAt!)}'
                        '${order.checkedBy != null ? ', ${order.checkedBy}' : ''}',
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          color: AppDesign.textLo,
                          fontSize: 12,
                        ),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _ownerBar(BulkOrder order) {
    return SectionCard(
      title: 'Owner',
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          _ownerButton(
            order.isChecked ? 'Uncheck' : 'Check',
            order.isChecked ? _uncheck : _check,
            enabled: order.isChecked
                ? order.itemsPaid + order.workersPaid == 0
                : true,
          ),
          _ownerButton(
            order.isReleased ? 'Unrelease' : 'Release',
            _toggleRelease,
          ),
          _ownerButton('Paid', _pay, enabled: order.balance > 0),
          _ownerButton('Cancel order', _cancelOrder),
        ],
      ),
    );
  }

  Widget _ownerButton(
    String label,
    VoidCallback onTap, {
    bool enabled = true,
  }) {
    return OutlinedButton(
      onPressed: _busy || !enabled ? null : onTap,
      child: Text(label),
    );
  }

  Widget _linesTable(BulkOrder? order, bool editable) {
    final released = order?.isReleased ?? false;
    final canTick = _canTake && released && order?.isOpen == true;
    return SectionCard(
      title: 'Items',
      child: LayoutBuilder(
        builder: (context, constraints) {
          final narrow = constraints.maxWidth < 600;
          if (narrow) {
            return Column(
              children: [
                for (final e in _lines) _lineCard(e, order, editable, canTick),
                if (editable)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: () => setState(() => _lines.add(_LineEdit())),
                      icon: const Icon(CupertinoIcons.add, size: 16),
                      label: const Text('Add row'),
                    ),
                  ),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: DataTable(
                  columnSpacing: 12,
                  columns: const [
                    DataColumn(label: Text('Qty')),
                    DataColumn(label: Text('Item')),
                    DataColumn(label: Text('Unit price')),
                    DataColumn(label: Text('Total')),
                    DataColumn(label: Text("Workers'")),
                    DataColumn(label: Text('✓')),
                  ],
                  rows: [
                    for (final e in _lines)
                      _lineRow(e, order, editable, canTick),
                  ],
                ),
              ),
              if (editable)
                TextButton.icon(
                  onPressed: () => setState(() => _lines.add(_LineEdit())),
                  icon: const Icon(CupertinoIcons.add, size: 16),
                  label: const Text('Add row'),
                ),
            ],
          );
        },
      ),
    );
  }

  DataRow _lineRow(
    _LineEdit e,
    BulkOrder? order,
    bool editable,
    bool canTick,
  ) {
    final line = e.original;
    final product = e.product;
    final untaken = line == null || order == null
        ? 0
        : BulkOrderMath.untaken(line, order.takes);
    final taken = line == null || order == null
        ? 0
        : BulkOrderMath.taken(line, order.takes);
    final listPrice = line?.listPriceMinorUnits ??
        (product == null
            ? 0
            : product.priceForUnitIndex(e.billedUnitIndex));
    final discounted = e.unitPriceMinor < listPrice && listPrice > 0;
    return DataRow(
      cells: [
        DataCell(
          SizedBox(
            width: 90,
            child: _qtyField(e, editable),
          ),
        ),
        DataCell(
          Builder(
            builder: (anchor) => InkWell(
              onTap: editable ? () => _pickProduct(e, anchor) : null,
              child: SizedBox(
                width: 160,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      product?.name ??
                          line?.productNameSnapshot ??
                          'Pick item',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: product == null && line == null
                            ? AppDesign.warning
                            : AppDesign.textHi,
                        fontSize: 13,
                      ),
                    ),
                    if (product != null && product.unitOptionCount > 1)
                      InkWell(
                        onTap: editable
                            ? () => _pickUnit(e, anchor)
                            : null,
                        child: Text(
                          e.unitLabel.isEmpty ? product.unit : e.unitLabel,
                          style: TextStyle(
                            color: AppDesign.accent,
                            fontSize: 11,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
        DataCell(
          SizedBox(
            width: 110,
            child: _moneyField(e.price, editable, 'Price'),
          ),
        ),
        DataCell(
          SizedBox(
            width: 90,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AmountText(e.lineTotalMinor),
                if (discounted)
                  Text(
                    MoneyUtils.formatBr(listPrice),
                    style: TextStyle(
                      color: AppDesign.textLo,
                      fontSize: 10,
                      height: 1.0,
                      decoration: TextDecoration.lineThrough,
                    ),
                  ),
              ],
            ),
          ),
        ),
        DataCell(
          SizedBox(
            width: 90,
            child: _moneyField(e.workers, editable, "Workers'"),
          ),
        ),
        DataCell(_tickCell(e, order, canTick, untaken, taken, editable)),
      ],
    );
  }

  Widget _tickCell(
    _LineEdit e,
    BulkOrder? order,
    bool canTick,
    int untaken,
    int taken,
    bool editable,
  ) {
    final line = e.original;
    if (line == null || order == null) return const SizedBox.shrink();
    final menu = _isOwner
        ? PopupMenuButton<String>(
            icon: Icon(
              CupertinoIcons.ellipsis,
              size: 16,
              color: AppDesign.textLo,
            ),
            onSelected: (v) {
              if (v == 'untake') _takeOrUntake(line, untake: true);
              if (v == 'cancel') _cancelLine(line);
            },
            itemBuilder: (_) => [
              if (taken > 0)
                const PopupMenuItem(value: 'untake', child: Text('Untake')),
              if (untaken > 0)
                const PopupMenuItem(
                  value: 'cancel',
                  child: Text('Cancel row'),
                ),
            ],
          )
        : const SizedBox.shrink();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          icon: Icon(
            CupertinoIcons.check_mark,
            size: 18,
            color: canTick && untaken > 0
                ? AppDesign.primary
                : AppDesign.textLo.withValues(alpha: 0.35),
          ),
          tooltip: untaken > 0 ? 'Take $untaken' : 'Nothing left to take',
          onPressed: canTick && untaken > 0
              ? () => _takeOrUntake(line, untake: false)
              : null,
        ),
        menu,
      ],
    );
  }

  Widget _lineCard(
    _LineEdit e,
    BulkOrder? order,
    bool editable,
    bool canTick,
  ) {
    final line = e.original;
    final product = e.product;
    final untaken = line == null || order == null
        ? 0
        : BulkOrderMath.untaken(line, order.takes);
    final taken = line == null || order == null
        ? 0
        : BulkOrderMath.taken(line, order.takes);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Builder(
            builder: (anchor) => InkWell(
              onTap: editable ? () => _pickProduct(e, anchor) : null,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      product?.name ??
                          line?.productNameSnapshot ??
                          'Pick item',
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (product != null && product.unitOptionCount > 1)
                    TextButton(
                      onPressed: editable
                          ? () => _pickUnit(e, anchor)
                          : null,
                      child: Text(e.unitLabel.isEmpty ? product.unit : e.unitLabel),
                    ),
                ],
              ),
            ),
          ),
          Row(
            children: [
              Expanded(child: _qtyField(e, editable)),
              const SizedBox(width: 8),
              Expanded(child: _moneyField(e.price, editable, 'Unit price')),
              const SizedBox(width: 8),
              Expanded(child: _moneyField(e.workers, editable, "Workers'")),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              AmountText(e.lineTotalMinor),
              const Spacer(),
              if (line != null)
                IconButton(
                  icon: Icon(
                    CupertinoIcons.check_mark,
                    size: 20,
                    color: canTick && untaken > 0
                        ? AppDesign.primary
                        : AppDesign.textLo.withValues(alpha: 0.35),
                  ),
                  onPressed: canTick && untaken > 0
                      ? () => _takeOrUntake(line, untake: false)
                      : null,
                ),
              if (_isOwner && line != null)
                PopupMenuButton<String>(
                  icon: Icon(
                    CupertinoIcons.ellipsis,
                    size: 18,
                    color: AppDesign.textLo,
                  ),
                  onSelected: (v) {
                    if (v == 'untake') _takeOrUntake(line, untake: true);
                    if (v == 'cancel') _cancelLine(line);
                  },
                  itemBuilder: (_) => [
                    if (taken > 0)
                      const PopupMenuItem(
                        value: 'untake',
                        child: Text('Untake'),
                      ),
                    if (untaken > 0)
                      const PopupMenuItem(
                        value: 'cancel',
                        child: Text('Cancel row'),
                      ),
                  ],
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _qtyField(_LineEdit e, bool editable) {
    return TextField(
      controller: e.qty,
      enabled: editable,
      keyboardType: TextInputType.numberWithOptions(decimal: true),
      decoration: purchasingInputDecoration('Qty'),
      onChanged: (_) => setState(() {}),
    );
  }

  Widget _moneyField(
    TextEditingController controller,
    bool editable,
    String hint,
  ) {
    return TextField(
      controller: controller,
      enabled: editable,
      keyboardType: TextInputType.number,
      decoration: purchasingInputDecoration(hint),
      onChanged: (_) => setState(() {}),
    );
  }

  Widget _totalsCard(BulkOrderTotals totals, BulkOrder? order) {
    return SectionCard(
      title: 'Totals',
      child: Column(
        children: [
          _totalRow('Items total', totals.itemsTotal),
          _totalRow("Workers' price total", totals.workersTotal),
          _totalRow('Grand total', totals.grandTotal, bold: true),
          if (order != null) ...[
            const Divider(height: 16),
            _totalRow('Paid', totals.itemsPaid + totals.workersPaid),
            _totalRow('Balance', totals.itemsBalance + totals.workersBalance),
          ],
        ],
      ),
    );
  }

  Widget _totalRow(String label, int minor, {bool bold = false}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                color: AppDesign.textLo,
                fontSize: 13,
                fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
              ),
            ),
          ),
          AmountText(minor),
        ],
      ),
    );
  }

  Widget _paymentsCard(BulkOrder order) {
    if (order.payments.isEmpty) return const SizedBox.shrink();
    return SectionCard(
      title: 'Payments',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final p in order.payments)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${formatPicklistDate(p.createdAt)} · '
                      '${p.isRefund ? 'Refund' : 'Payment'} · '
                      '${p.method == 'CASH' ? 'Cash' : 'Bank'}',
                      style: TextStyle(color: AppDesign.textLo, fontSize: 12),
                    ),
                  ),
                  AmountText(
                    p.isRefund ? -p.amountMinorUnits : p.amountMinorUnits,
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
