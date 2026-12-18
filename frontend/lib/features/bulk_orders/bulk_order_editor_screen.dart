import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:uuid/uuid.dart';

import '../../core/feedback/feedback.dart';
import '../../core/pickers/pickers.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/templates/bulk_order_print.dart';
import '../../core/take/take_widgets.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';

/// Bulk order editor / detail (Round 3, D2, mockup 03).
///
/// Item-first table picked like POS (no workers' price column, no tick
/// column), a required saved customer and a required store the owner picks,
/// the totals card with the workers' price breakdown, and the "Order steps"
/// stepper: Created → Check → Paid → Release → Workers take → Finished.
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
  int? onHandMilli;
  bool priceIsAuto = false;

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
      product?.unitFactorMilliunitsAt(billedUnitIndex) ??
      original?.unitFactorMilliunits ??
      1000;

  String get unitLabel =>
      product?.unitLabelAt(billedUnitIndex) ?? original?.unitLabel ?? '';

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
  static const _uuid = Uuid();

  BulkOrder? _order;
  final List<_LineEdit> _lines = [];
  final FocusNode _searchFocus = FocusNode();
  PosCustomer? _customer;
  PosSellableStore? _store;
  List<PosCustomer> _customers = const [];
  List<PosSellableStore> _stores = const [];
  bool _loading = true;
  String? _loadError;

  bool get _isOwner => widget.currentUser.role == 'OWNER';
  bool get _canEnter => _isOwner || widget.currentUser.can('bulk_orders');
  bool get _canTake => _isOwner || widget.currentUser.can('bulk_orders_take');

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
    if (o == null) return _canEnter;
    if (!o.isOpen) return false;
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

  @override
  void dispose() {
    for (final e in _lines) {
      e.dispose();
    }
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _initAsync() async {
    try {
      final credit = widget.creditRepository;
      if (credit != null) {
        _customers = (await credit.listCustomers())
            .where((c) => c.name != 'Walk-in Customer')
            .toList();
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
        _store = _stores.where((s) => s.id == fresh.storeId).firstOrNull;
        await _hydrateLines(fresh);
      }
    } catch (e) {
      _loadError = friendlyError(e);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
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
          break;
        }
      } catch (_) {
        // The stored snapshot (name, unit, factor, prices) still renders
        // the row and its total.
      }
    }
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
          id: original?.id ?? _uuid.v4(),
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
              e.product?.priceForUnitIndex(e.billedUnitIndex) ??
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
    if (_customer?.id != o.customerId || _store?.id != o.storeId) return true;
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

  String? get _saveProblem {
    if (_customer == null) return 'Pick a saved customer.';
    if (_store == null) return 'Pick the store the goods leave from.';
    final live = _lines.where((e) => e.product != null || e.original != null);
    if (live.isEmpty) return 'Add at least one item.';
    for (final e in live) {
      if (e.quantityMilli <= 0) return 'Every item needs a quantity above 0.';
      if (MoneyUtils.stringToMinorUnits(e.price.text.trim()) == null) {
        return 'Enter a price for ${e.name}.';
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
  Future<void> _save({String? refundMethod}) async {
    final order = _draftOrder();
    final isNew = _order == null;
    try {
      await widget.repository.save(
        order: order,
        userId: widget.currentUser.id,
        refundMethod: refundMethod,
      );
    } catch (e) {
      if (!mounted) return;
      final msg = friendlyError(e);
      if (refundMethod == null && msg.contains('Refund needed')) {
        final method = await _askRefundMethod(msg);
        if (method != null && mounted) await _save(refundMethod: method);
        return;
      }
      await showResult(
        context,
        ok: false,
        title: isNew ? 'Bulk order not saved' : 'Changes not saved',
        detail: msg,
      );
      return;
    }
    if (!mounted) return;
    await showResult(
      context,
      ok: true,
      title: isNew ? 'Bulk order saved' : 'Changes saved',
      detail:
          '${_customer?.name ?? ''} · '
          '${MoneyUtils.formatBr(_itemsTotal + _workersTotal)}',
    );
    if (!mounted) return;
    if (isNew) {
      Navigator.of(context).pop(true);
    } else {
      await _reload();
    }
  }

  Future<String?> _askRefundMethod(String message) {
    return showDialog<String>(
      context: context,
      builder: (ctx) => KitDialog(
        title: 'Refund needed',
        body: [
          Text(
            message,
            style: TextStyle(
              color: AppDesign.textSecondary,
              fontSize: 13.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
          const SizedBox(height: 8),
          const KitLabel('Pay the refund from'),
        ],
        actions: [
          BusyButton(
            label: 'Back',
            style: BusyButtonStyle.outline,
            onPressed: () async => Navigator.of(ctx).pop(),
          ),
          BusyButton(
            label: 'Bank',
            style: BusyButtonStyle.blue,
            onPressed: () async => Navigator.of(ctx).pop('BANK'),
          ),
          BusyButton(
            label: 'Cash',
            onPressed: () async => Navigator.of(ctx).pop('CASH'),
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------- order actions --
  Future<void> _reload() async {
    final id = _order?.id;
    if (id == null) return;
    try {
      final fresh = await widget.repository.get(id);
      await _hydrateLines(fresh);
      if (!mounted) return;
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

  Future<void> _check() => _step(
    () => widget.repository.check(_order!.id, userId: widget.currentUser.id),
    success: 'Order checked',
    fail: 'Order not checked',
  );

  Future<void> _uncheck() => _step(
    () => widget.repository.uncheck(_order!.id, userId: widget.currentUser.id),
    success: 'Check removed',
    fail: 'Check not removed',
  );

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

  /// "Mark paid…" (owner, sets the Paid step) and "Record payment" (later
  /// extra payments). Cash and bank may both be 0 when the whole balance
  /// stays on the customer's credit.
  Future<void> _pay({required bool setsStep}) async {
    final order = _order!;
    final balance = order.balance;
    final cash = TextEditingController();
    final bank = TextEditingController();
    final done = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final c = cash.text.trim().isEmpty
              ? 0
              : MoneyUtils.stringToMinorUnits(cash.text.trim()) ?? -1;
          final b = bank.text.trim().isEmpty
              ? 0
              : MoneyUtils.stringToMinorUnits(bank.text.trim()) ?? -1;
          final credit = balance - c - b;
          String? problem;
          if (c < 0 || b < 0) {
            problem = 'Enter amounts like 1500 or 1500.50.';
          } else if (credit < 0) {
            problem = 'Cash + bank can not be more than the balance.';
          } else if (!setsStep && c + b == 0) {
            problem = 'Enter the cash or bank amount received.';
          }
          return KitDialog(
            title: setsStep ? 'Mark paid' : 'Record payment',
            badge: StatusChip(order.numberLabelOrBlank, tone: StatusTone.blue),
            body: [
              SummaryRow('Balance', formatMoney(balance), bold: true),
              const SizedBox(height: 8),
              const KitLabel('Cash'),
              KitTextField(
                fieldKey: const Key('bulk_pay_cash'),
                controller: cash,
                numeric: true,
                hint: '0.00',
                onChanged: (_) => setLocal(() {}),
              ),
              const SizedBox(height: 10),
              const KitLabel('Bank transfer'),
              KitTextField(
                fieldKey: const Key('bulk_pay_bank'),
                controller: bank,
                numeric: true,
                hint: '0.00',
                onChanged: (_) => setLocal(() {}),
              ),
              const SizedBox(height: 8),
              SummaryRow(
                'Left on credit',
                credit < 0 ? '—' : formatMoney(credit),
                bold: true,
                tone: credit > 0 ? SummaryTone.amber : SummaryTone.normal,
              ),
              if (problem != null) ...[
                const SizedBox(height: 6),
                Text(
                  problem,
                  style: TextStyle(
                    color: AppDesign.amountAmber,
                    fontSize: 12,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ],
            ],
            actions: [
              BusyButton(
                label: 'Cancel',
                style: BusyButtonStyle.outline,
                onPressed: () async => Navigator.of(ctx).pop(false),
              ),
              BusyButton(
                key: const Key('bulk_pay_save'),
                label: setsStep ? 'Mark paid' : 'Save payment',
                onPressed: problem != null
                    ? null
                    : () async {
                        if (c + b > 0) {
                          final short = await _stockShortfalls(order);
                          if (short.isNotEmpty && ctx.mounted) {
                            final go = await confirmAction(
                              ctx,
                              title: 'Stock is short',
                              message: short.join('\n'),
                              confirmLabel: 'Save anyway',
                            );
                            if (!go) return;
                          }
                        }
                        if (!ctx.mounted) return;
                        final ok = await runAction<bool>(
                          ctx,
                          action: () async {
                            if (c + b > 0) {
                              await widget.repository.pay(
                                orderId: order.id,
                                cashMinorUnits: c,
                                bankMinorUnits: b,
                                userId: widget.currentUser.id,
                              );
                            }
                            if (setsStep && !order.isPaidStep) {
                              await widget.repository.markPaidStep(
                                order.id,
                                userId: widget.currentUser.id,
                              );
                            }
                            return true;
                          },
                          successTitle: setsStep
                              ? 'Marked paid'
                              : 'Payment saved',
                          successDetail: (_) => credit > 0
                              ? '${formatMoney(credit)} left on credit'
                              : MoneyUtils.formatBr(c + b),
                          failTitle: 'Payment not saved',
                        );
                        if (ok == true && ctx.mounted) {
                          Navigator.of(ctx).pop(true);
                        }
                      },
              ),
            ],
          );
        },
      ),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      cash.dispose();
      bank.dispose();
    });
    if (done == true && mounted) await _reload();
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
        for (final m in matches) {
          if (m.product.id != line.productId) continue;
          if (m.onHandMilliunits < smallest) {
            out.add(
              '${line.productNameSnapshot}: needs '
              '${m.product.formatStockBreakdown(smallest)}, has '
              '${m.product.formatStockBreakdown(m.onHandMilliunits)}',
            );
          }
          break;
        }
      } catch (_) {
        // A failed stock lookup never blocks the payment.
      }
    }
    return out;
  }

  Future<String?> _refundMethodIfNeeded(BulkOrder order) async {
    final needed = BulkOrderMath.refundNeeded(order.totals);
    if (needed.itemsRefund + needed.workersRefund <= 0) return '';
    return _askRefundMethod(
      'A refund of '
      '${MoneyUtils.formatBr(needed.itemsRefund + needed.workersRefund)} '
      'is owed to the customer.',
    );
  }

  Future<void> _cancelOrder() async {
    final order = _order!;
    final ok = await confirmAction(
      context,
      title: 'Cancel this bulk order?',
      message: 'Every item not taken yet is cancelled.',
      confirmLabel: 'Cancel order',
      danger: true,
    );
    if (!ok || !mounted) return;
    final method = await _refundMethodIfNeeded(order);
    if (method == null || !mounted) return;
    await _step(
      () => widget.repository.cancelLines(
        orderId: order.id,
        refundMethod: method.isEmpty ? null : method,
        userId: widget.currentUser.id,
      ),
      success: 'Order cancelled',
      fail: 'Order not cancelled',
    );
  }

  Future<void> _cancelLine(BulkOrderLine line) async {
    final order = _order!;
    final untaken = BulkOrderMath.untaken(line, order.takes);
    if (untaken <= 0) return;
    await showTakeQuantitySheet(
      context,
      title: 'Cancel ${line.productNameSnapshot}',
      unitLabel: line.unitLabel ?? '',
      maxMilli: untaken,
      caption:
          'Up to ${MoneyUtils.milliunitsToString(untaken)} '
          '${line.unitLabel ?? ''} not taken yet',
      confirmLabel: 'Cancel quantity',
      onConfirm: (milli) async {
        final method = await _refundMethodIfNeeded(order);
        if (method == null || !mounted) return false;
        final ok = await runAction<bool>(
          context,
          action: () async {
            await widget.repository.cancelLines(
              orderId: order.id,
              quantitiesMilliunits: {line.id: milli},
              refundMethod: method.isEmpty ? null : method,
              userId: widget.currentUser.id,
            );
            return true;
          },
          successTitle: 'Quantity cancelled',
          successDetail: (_) =>
              '${line.productNameSnapshot} '
              '${MoneyUtils.milliunitsToString(milli)} ${line.unitLabel ?? ''}',
          failTitle: 'Not cancelled',
        );
        return ok == true;
      },
    );
    if (mounted) await _reload();
  }

  Future<void> _takeOrReturn(BulkOrderLine line, {required bool back}) async {
    final order = _order!;
    final available = back
        ? BulkOrderMath.taken(line, order.takes)
        : BulkOrderMath.untaken(line, order.takes);
    if (available <= 0) return;
    final unit = line.unitLabel ?? '';
    await showTakeQuantitySheet(
      context,
      title: '${back ? 'Return' : 'Take'} ${line.productNameSnapshot}',
      unitLabel: unit,
      maxMilli: available,
      confirmLabel: back ? 'Confirm return' : 'Confirm take',
      onConfirm: (milli) async {
        final ok = await runAction<bool>(
          context,
          action: () async {
            if (back) {
              await widget.repository.untake(
                lineId: line.id,
                quantityMilliunits: milli,
                userId: widget.currentUser.id,
              );
            } else {
              await widget.repository.take(
                lineId: line.id,
                quantityMilliunits: milli,
                userId: widget.currentUser.id,
              );
            }
            return true;
          },
          successTitle: back ? 'Returned' : 'Taken',
          successDetail: (_) =>
              '${line.productNameSnapshot} '
              '${MoneyUtils.milliunitsToString(milli)} $unit',
          failTitle: back ? 'Not returned' : 'Not taken',
        );
        return ok == true;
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
    for (final e in _lines) {
      if (e.productId == match.product.id &&
          e.billedUnitIndex == 0 &&
          e.original == null) {
        e.qty.text = MoneyUtils.milliunitsToString(e.quantityMilli + 1000);
        setState(() {});
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) e.qtyFocus.requestFocus();
        });
        return;
      }
    }
    final e = _LineEdit()
      ..product = match.product
      ..onHandMilli = match.onHandMilliunits
      ..billedUnitIndex = 0
      ..priceIsAuto = true
      ..workersMinor = match.product.workersPriceForUnitIndex(0);
    e.qty.text = '1';
    e.price.text = MoneyUtils.minorUnitsToString(
      match.product.priceForUnitIndex(0),
    );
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
      if (e.priceIsAuto || e.original != null) {
        e.price.text = MoneyUtils.minorUnitsToString(
          product.priceForUnitIndex(index),
        );
      }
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
      _store = _stores.firstWhere((s) => s.id == id);
    });
  }

  // -------------------------------------------------------------- build --
  @override
  Widget build(BuildContext context) {
    final order = _order;
    final title = order == null
        ? 'New bulk order'
        : order.orderNo == null
        ? 'Bulk order'
        : 'Bulk order ${order.numberLabel}';
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: title,
        chips: [
          if (order != null) _stepChip(order),
          if (order != null && order.orderNo == null)
            const StatusChip('Not synced yet'),
        ],
        actions: [if (order != null) ..._orderActions(order)],
      ),
      body: AppBackground(child: _body()),
    );
  }

  List<Widget> _orderActions(BulkOrder order) {
    final fileName = printFileName(
      'BulkOrder',
      order.numberLabel,
      date: order.createdAt,
    );
    Future<pw.Document> build() async => buildBulkOrderPrint(
      model: BulkOrderPrintModel.fromOrder(order),
      header: await loadPrintHeader(),
    );
    final untaken = order.lines.any(
      (l) => !l.isDeleted && BulkOrderMath.untaken(l, order.takes) > 0,
    );
    final paidAny = order.itemsPaid + order.workersPaid > 0;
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
          if (order.isOpen && order.isPaidStep && order.balance > 0)
            MoreMenuItem(
              label: 'Record payment',
              onTap: () => _pay(setsStep: false),
            ),
          if (_isOwner && order.isOpen && order.isChecked && !paidAny)
            MoreMenuItem(
              label: 'Remove check',
              enabled: !order.isReleased,
              onTap: _uncheck,
            ),
          if (_isOwner && order.isOpen && order.isReleased)
            MoreMenuItem(label: 'Remove release', onTap: _unrelease),
          if (_isOwner && order.isOpen && untaken)
            MoreMenuItem(
              label: 'Cancel order',
              danger: true,
              onTap: _cancelOrder,
            ),
        ],
      ),
    ];
  }

  Widget _stepChip(BulkOrder order) {
    final (text, tone) = switch (order.step) {
      BulkOrderStep.created => ('Not checked', StatusTone.amber),
      BulkOrderStep.checked => ('Checked', StatusTone.blue),
      BulkOrderStep.paid => ('Paid', StatusTone.blue),
      BulkOrderStep.released => ('Released', StatusTone.purple),
      BulkOrderStep.finished => ('Finished', StatusTone.green),
      BulkOrderStep.cancelled => ('Cancelled', StatusTone.red),
    };
    return StatusChip(text, tone: tone);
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
    final saveLabel = order == null ? 'Save bulk order' : 'Save changes';
    final grand = _itemsTotal + _workersTotal;
    return EditorLayout(
      main: [_topCard(editable), _itemsTable(editable)],
      side: [
        _totalsCard(order),
        if (editable && (order == null || _dirty))
          BusyButton(
            key: const Key('bulk_save'),
            label: saveLabel,
            big: true,
            onPressed: canSave ? () => _save() : null,
          ),
        if (editable && problem != null && _lines.isNotEmpty)
          Text(
            problem,
            style: TextStyle(
              color: AppDesign.amountAmber,
              fontSize: 12,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        if (order != null) _stepsCard(order),
        if (order != null && order.payments.isNotEmpty) _paymentsCard(order),
      ],
      bottomBar: editable && (order == null || _dirty)
          ? EditorBottomBar(
              caption: 'Grand total',
              value: MoneyUtils.formatBr(grand),
              button: BusyButton(
                label: saveLabel,
                onPressed: canSave ? () => _save() : null,
              ),
            )
          : null,
    );
  }

  Widget _topCard(bool editable) {
    final order = _order;
    final customerField = CustomerTypeAhead(
      credit: widget.creditRepository,
      customers: _customers,
      selected: _customer,
      locked: !editable || widget.creditRepository == null,
      onChanged: (c) => setState(() => _customer = c),
      onCreated: (c) => setState(() {
        if (!_customers.any((x) => x.id == c.id)) {
          _customers = [..._customers, c];
        }
      }),
    );
    final storeField = KitSelect<String>(
      key: const Key('bulk_store_select'),
      value: _store?.id,
      hint: 'Pick a store',
      height: 46,
      options: [for (final s in _stores) KitOption(s.id, s.name)],
      onChanged: !editable || _anythingTaken ? null : _changeStore,
    );
    final date = Text(
      formatAddisDateTime(order?.createdAt ?? DateTime.now()),
      style: TextStyle(
        color: AppDesign.textStrong,
        fontSize: 14,
        fontFamily: AppDesign.fontBody,
      ),
    );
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

  String _itemSub(_LineEdit e) {
    final order = _order;
    final original = e.original;
    final parts = <String>[];
    if (order != null && original != null && order.isReleased) {
      final taken = BulkOrderMath.taken(original, order.takes);
      final live = BulkOrderMath.activeQty(original);
      parts.add(
        taken >= live && live > 0
            ? 'Taken ✓'
            : '${MoneyUtils.milliunitsToString(taken)} of '
                  '${MoneyUtils.milliunitsToString(live)} taken',
      );
    }
    final product = e.product;
    if (product != null && e.onHandMilli != null) {
      parts.add(
        '${product.formatStockBreakdown(e.onHandMilli!)} '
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

  Widget _unitCell(_LineEdit e, bool editable) {
    final product = e.product;
    if (product == null || !editable || _lineLocked(e)) {
      return LineTextCell(e.unitLabel);
    }
    return KitSelect<int>(
      value: e.billedUnitIndex,
      options: [
        for (var i = 0; i < product.unitOptionCount; i++)
          KitOption(
            i,
            product.unitLabelAt(i),
            sub: formatMoney(product.priceForUnitIndex(i)),
          ),
      ],
      onChanged: product.unitOptionCount <= 1 ? null : (i) => _setUnit(e, i),
    );
  }

  Widget _qtyCell(_LineEdit e, bool editable, int index) => KitTextField(
    fieldKey: ValueKey('bulk_qty_$index'),
    controller: e.qty,
    focusNode: e.qtyFocus,
    numeric: true,
    alignRight: true,
    enabled: editable,
    onChanged: (_) => setState(() {}),
    onSubmitted: (_) => _searchFocus.requestFocus(),
  );

  Widget _priceCell(_LineEdit e, bool editable, int index) => KitTextField(
    fieldKey: ValueKey('bulk_price_$index'),
    controller: e.price,
    numeric: true,
    alignRight: true,
    enabled: editable,
    onChanged: (_) => setState(() => e.priceIsAuto = false),
    onSubmitted: (_) => _searchFocus.requestFocus(),
  );

  Widget _rowAction(_LineEdit e, bool editable) {
    final order = _order;
    final original = e.original;
    if (order != null && original != null) {
      final taken = BulkOrderMath.taken(original, order.takes);
      final untaken = BulkOrderMath.untaken(original, order.takes);
      final items = <MoreMenuItem>[
        if (_canTake && order.isOpen && order.isReleased && untaken > 0)
          MoreMenuItem(
            label: 'Take…',
            onTap: () => _takeOrReturn(original, back: false),
          ),
        if (_isOwner && taken > 0)
          MoreMenuItem(
            label: 'Return taken…',
            onTap: () => _takeOrReturn(original, back: true),
          ),
        if (_isOwner && order.isOpen && untaken > 0)
          MoreMenuItem(
            label: 'Cancel quantity…',
            danger: true,
            onTap: () => _cancelLine(original),
          ),
        if (editable && taken == 0)
          MoreMenuItem(
            label: 'Remove item',
            danger: true,
            onTap: () => _removeLine(e),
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
            disabledHint: 'Pick the store first',
            search: _searchItems,
            onPicked: _addProduct,
          )
        : null;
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
          LineItemCell(e.name, sub: _itemSub(e)),
          _unitCell(e, rowEditable),
          _qtyCell(e, rowEditable, i),
          _priceCell(e, rowEditable, i),
          LineAmountCell(
            formatMoney(e.lineTotalMinor),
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
                  child: LineItemCell('${i + 1}. ${e.name}', sub: _itemSub(e)),
                ),
                LineAmountCell(
                  formatMoney(e.lineTotalMinor),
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
                    max: 1 << 40,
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

  Widget _totalsCard(BulkOrder? order) {
    final items = _itemsTotal;
    final workers = _workersTotal;
    final grand = items + workers;
    final breakdown = _workersBreakdown;
    final paid = order == null ? 0 : order.itemsPaid + order.workersPaid;
    final balance = grand - paid;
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
          const KitDivider(),
          SummaryRow(
            'Grand total',
            MoneyUtils.formatBr(grand),
            big: true,
            tone: SummaryTone.green,
          ),
          if (order != null) ...[
            SummaryRow('Paid', formatMoney(paid)),
            SummaryRow(
              'Balance',
              formatMoney(balance < 0 ? 0 : balance),
              bold: true,
              tone: balance > 0 ? SummaryTone.amber : SummaryTone.normal,
            ),
          ],
        ],
      ),
    );
  }

  Widget _stepsCard(BulkOrder order) {
    final live = order.lines.where((l) => !l.isDeleted).toList();
    final takenCount = live
        .where(
          (l) =>
              BulkOrderMath.activeQty(l) > 0 &&
              BulkOrderMath.untaken(l, order.takes) <= 0,
        )
        .length;
    final finished = order.step == BulkOrderStep.finished;
    String when(DateTime? t) => t == null ? '' : formatAddisDateTime(t);
    final steps = <_Step>[
      _Step('Created', done: true, note: when(order.createdAt)),
      _Step('Check', done: order.isChecked, note: when(order.checkedAt)),
      _Step(
        'Paid',
        done: order.isPaidStep,
        note: order.isPaidStep
            ? when(order.paidStepAt)
            : (order.itemsPaid + order.workersPaid > 0
                  ? '${formatMoney(order.itemsPaid + order.workersPaid)} received'
                  : ''),
      ),
      _Step('Release', done: order.isReleased, note: when(order.releasedAt)),
      _Step(
        'Workers take',
        done: finished,
        note: order.isReleased
            ? '$takenCount of ${live.length} items taken'
            : '',
      ),
      _Step('Finished', done: finished),
    ];
    final next = steps.indexWhere((s) => !s.done);
    Widget? action;
    if (order.isOpen && _isOwner) {
      if (!order.isChecked) {
        action = BusyButton(
          key: const Key('bulk_step_check'),
          label: 'Check order',
          onPressed: _dirty ? null : _check,
        );
      } else if (!order.isPaidStep) {
        action = BusyButton(
          key: const Key('bulk_step_paid'),
          label: 'Mark paid…',
          onPressed: _dirty ? null : () => _pay(setsStep: true),
        );
      } else if (!order.isReleased) {
        action = BusyButton(
          key: const Key('bulk_step_release'),
          label: 'Release to workers',
          style: BusyButtonStyle.blue,
          onPressed: _dirty ? null : _release,
        );
      }
    }
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const KitCardTitle('Order steps'),
          const SizedBox(height: 6),
          if (order.isCancelled)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: StatusChip('Cancelled', tone: StatusTone.red),
            ),
          for (var i = 0; i < steps.length; i++)
            _StepRow(
              step: steps[i],
              current: !order.isCancelled && i == next,
              last: i == steps.length - 1,
            ),
          if (action != null) ...[const SizedBox(height: 10), action],
        ],
      ),
    );
  }

  Widget _paymentsCard(BulkOrder order) {
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const KitCardTitle('Payments'),
          const SizedBox(height: 4),
          for (final p in order.payments)
            SummaryRow(
              '${formatAddisDateTime(p.createdAt)} · '
                  '${p.isRefund ? 'Refund' : 'Payment'} · '
                  '${p.method == 'CASH' ? 'Cash' : 'Bank'}',
              '${p.isRefund ? '−' : ''}${formatMoney(p.amountMinorUnits)}',
              tone: p.isRefund ? SummaryTone.red : SummaryTone.normal,
            ),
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
