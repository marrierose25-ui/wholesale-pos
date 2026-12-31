import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../core/shell/refresh.dart';
import '../../core/feedback/feedback.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/print_table.dart';
import '../../core/take/take_widgets.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';

/// One warehouse list: header card with the
/// customer and date, then the items table (Item | Ordered | Given | Left |
/// [Give]) with a ⋮ per row: Give…, Edit the sale, Delete entry. Give opens the
/// quantity sheet starting at 0. The screen ⋮ has Give all, Print list and
/// Delete list (owner / warehouse tick). A COMPLETED list is frozen so closed
/// history can never be restated.
class PicklistDetailScreen extends StatefulWidget {
  final PicklistRepository repository;
  final Picklist picklist;

  /// Who gives the goods.
  final String? userId;

  /// Delete entries and the list itself (warehouse tick or owner).
  final bool canEdit;

  /// Entries and the whole list. Null: the same as [canEdit].
  final bool? canDeleteList;

  /// Give quantities (fill tick, warehouse tick or owner).
  final bool canTake;

  /// The owner only: take a give back.
  final bool canUndoGive;

  /// Takes goods off the list of a normal sale through the sale itself: the
  /// whole sale (void) or some items (return), so the stock comes back. True =
  /// done, false = cancelled, null = not such a sale: the list just changes.
  final Future<bool?> Function(BuildContext context, {required bool wholeList})?
  onTakeOffSale;

  /// Opens the items of the list's sale. What a list asks for is the sale's:
  /// only there do the stock and the money change with it. Null hides it.
  final Future<bool> Function(BuildContext context)? onEditSale;

  const PicklistDetailScreen({
    super.key,
    required this.repository,
    required this.picklist,
    this.userId,
    this.canEdit = true,
    this.canDeleteList,
    this.canTake = true,
    this.canUndoGive = false,
    this.onTakeOffSale,
    this.onEditSale,
  });

  @override
  State<PicklistDetailScreen> createState() => _PicklistDetailScreenState();
}

class _PicklistDetailScreenState extends State<PicklistDetailScreen> {
  List<PicklistItem> _items = const [];
  bool _isLoading = true;
  String? _error;
  late String _status = widget.picklist.status;
  bool _changed = false;

  bool get _readOnly => _status == Picklist.statusCompleted;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _isLoading = _items.isEmpty;
      _error = null;
    });
    try {
      final items = await widget.repository.getItems(widget.picklist.id);
      if (!mounted) return;
      setState(() {
        _items = items;
        _status = _deriveStatus(items);
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _error = friendlyError(e);
      });
    }
  }

  /// Mirrors the repository's derivation so the local chip matches.
  static String _deriveStatus(List<PicklistItem> items) {
    if (items.isEmpty) return Picklist.statusPending;
    if (items.every((i) => i.isFulfilled)) return Picklist.statusCompleted;
    if (items.every((i) => i.takenQty <= 0)) return Picklist.statusPending;
    return Picklist.statusPartial;
  }

  Future<void> _give(PicklistItem item) async {
    final left = item.requestedQty - item.takenQty;
    if (left <= 0) return;
    await showTakeQuantitySheet(
      context,
      title: 'Give ${item.productName}',
      unitLabel: item.unit ?? '',
      maxMilli: item.leftMilliunits,
      wholeOnly: item.qtyScale == 1,
      onConfirm: (milli) async {
        final n = milli ~/ (1000 ~/ item.qtyScale);
        final ok = await runAction<bool>(
          context,
          action: () async {
            await widget.repository.updateItemQuantities(widget.picklist.id, [
              item.copyWith(
                takenQty: item.takenQty + n,
                updatedAt: DateTime.now(),
              ),
            ], userId: widget.userId);
            return true;
          },
          successTitle: 'Given',
          successDetail: (_) =>
              '${item.productName} ${item.formatQty(n)} ${item.unit ?? ''}'.trim(),
          failTitle: 'Not given',
        );
        return ok == true;
      },
    );
    _changed = true;
    if (mounted) await _load();
  }

  Future<void> _editSale() async {
    if (!await widget.onEditSale!(context) || !mounted) return;
    _changed = true;
    await _load();
    if (mounted && _items.isEmpty) Navigator.of(context).pop(true);
  }

  /// Soft-deletes one line. Deleting the last line also removes the header,
  /// so the screen pops and the queue refreshes.
  Future<void> _deleteItem(PicklistItem item) async {
    if (_readOnly || !(widget.canDeleteList ?? widget.canEdit)) return;
    if (await _tookOffSale(wholeList: false)) return;
    if (!mounted) return;
    final confirmed = await confirmAction(
      context,
      title: 'Delete this entry?',
      message:
          '"${item.productName}" is removed from this list on every device.',
      confirmLabel: 'Delete entry',
      danger: true,
    );
    if (!confirmed || !mounted) return;
    final ok = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.deletePicklistItem(widget.picklist.id, item.id);
        return true;
      },
      successTitle: 'Entry deleted',
      successDetail: (_) => item.productName,
      failTitle: 'Entry not deleted',
    );
    if (ok != true || !mounted) return;
    _changed = true;
    await _load();
    if (!mounted) return;
    if (_items.isEmpty) Navigator.of(context).pop(true);
  }

  Future<void> _undoGive(PicklistItem item) async {
    if (!widget.canUndoGive || item.takenQty <= 0) return;
    await showTakeQuantitySheet(
      context,
      title: 'Undo give ${item.productName}',
      unitLabel: item.unit ?? '',
      maxMilli: item.takenQty * (1000 ~/ item.qtyScale),
      confirmLabel: 'Undo give',
      wholeOnly: item.qtyScale == 1,
      onConfirm: (milli) async {
        final n = milli ~/ (1000 ~/ item.qtyScale);
        final qty = '${item.formatQty(n)} ${item.unit ?? ''}'.trim();
        final yes = await confirmAction(
          context,
          title: 'Undo giving $qty of ${item.productName}?',
          message: 'The list opens again.',
          confirmLabel: 'Undo give',
          danger: true,
        );
        if (!yes || !mounted) return false;
        final ok = await runAction<bool>(
          context,
          action: () async {
            await widget.repository.undoGive(
              widget.picklist.id,
              item.id,
              n,
              userId: widget.userId!,
            );
            return true;
          },
          successTitle: 'Give undone',
          successDetail: (_) => '${item.productName} $qty',
          failTitle: 'Not undone',
        );
        return ok == true;
      },
    );
    _changed = true;
    if (mounted) await _load();
  }

  Future<void> _undoAllGives() async {
    final given = _items.where((i) => i.takenQty > 0).toList();
    if (!widget.canUndoGive || given.isEmpty) return;
    final yes = await confirmAction(
      context,
      title: 'Undo all gives of this list?',
      message: 'The list opens again.',
      confirmLabel: 'Undo give',
      danger: true,
    );
    if (!yes || !mounted) return;
    await runAction<bool>(
      context,
      action: () async {
        for (final i in given) {
          await widget.repository.undoGive(
            widget.picklist.id,
            i.id,
            i.takenQty,
            userId: widget.userId!,
          );
        }
        return true;
      },
      successTitle: 'Give undone',
      failTitle: 'Not undone',
    );
    _changed = true;
    if (mounted) await _load();
  }

  /// Marks every not-given item as fully given (the owner's force-finish).
  Future<void> _giveAll() async {
    if (_readOnly || !widget.canTake) return;
    final left = _items.where((i) => !i.isFulfilled).length;
    if (left == 0) return;
    final ok = await confirmAction(
      context,
      title: 'Give all remaining items?',
      message:
          '$left ${left == 1 ? 'item is' : 'items are'} not given yet. '
          'They will be marked as given.',
      confirmLabel: 'Give all',
    );
    if (!ok || !mounted) return;
    final done = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.updateItemQuantities(widget.picklist.id, [
          for (final i in _items)
            if (!i.isFulfilled)
              i.copyWith(takenQty: i.requestedQty, updatedAt: DateTime.now()),
        ], userId: widget.userId);
        return true;
      },
      successTitle: 'List given',
      successDetail: (_) => widget.picklist.customerName,
      failTitle: 'List not given',
    );
    if (done == true) {
      _changed = true;
      await _load();
    }
  }

  /// True when the sale handled it, so there is nothing left to delete here.
  Future<bool> _tookOffSale({required bool wholeList}) async {
    final handler = widget.onTakeOffSale;
    if (widget.picklist.saleId == null || handler == null) return false;
    final done = await handler(context, wholeList: wholeList);
    if (done == null) return false;
    if (done && mounted) {
      _changed = true;
      await _load();
      if (mounted && _items.isEmpty) Navigator.of(context).pop(true);
    }
    return true;
  }

  /// Soft-deletes the whole list (owner / warehouse tick, as today).
  Future<void> _deleteList() async {
    if (_readOnly || !(widget.canDeleteList ?? widget.canEdit)) return;
    if (await _tookOffSale(wholeList: true)) return;
    if (!mounted) return;
    final ok = await confirmAction(
      context,
      title: 'Delete this list?',
      message:
          'The list for "${widget.picklist.customerName}" and all its items '
          'are removed from every device.'
          '${widget.picklist.saleId == null ? '' : ' The goods stay with the '
                    'sale. To bring them back to the stock, void the sale.'}',
      confirmLabel: 'Delete list',
      danger: true,
    );
    if (!ok || !mounted) return;
    final done = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.deletePicklist(widget.picklist.id);
        return true;
      },
      successTitle: 'List deleted',
      successDetail: (_) => widget.picklist.customerName,
      failTitle: 'List not deleted',
    );
    if (done == true && mounted) Navigator.of(context).pop(true);
  }

  Future<pw.Document> _printList() async {
    final name =
        widget.picklist.customerName.trim().isEmpty
            ? 'Store refill'
            : widget.picklist.customerName.trim();
    return buildTablePrint(
      title: 'Warehouse list',
      subtitle: name,
      header: await loadPrintHeader(),
      headers: const ['Item', 'Ordered', 'Given', 'Left'],
      rightAligned: const {1, 2, 3},
      rows: [
        for (final i in _items)
          [
            i.productName,
            _qty(i.formatQty(i.requestedQty), i.unit),
            i.formatQty(i.takenQty),
            i.formatQty(i.requestedQty - i.takenQty),
          ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.picklist;
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: p.customerName.trim().isEmpty ? 'Store refill' : p.customerName,
        chips: [_statusChip()],
        onBack: () => Navigator.of(context).pop(_changed ? true : null),
        actions: [
          RefreshButton(onRefresh: _load),
          MoreMenu(
            tooltip: 'List options',
            items: [
              if (!_readOnly &&
                  widget.canTake &&
                  _items.any((i) => !i.isFulfilled))
                MoreMenuItem(label: 'Give all', onTap: _giveAll),
              if (widget.canUndoGive && _items.any((i) => i.takenQty > 0))
                MoreMenuItem(label: 'Undo all gives', onTap: _undoAllGives),
              MoreMenuItem(
                label: 'Print list',
                onTap: () => printDocument(
                  context,
                  _printList,
                  printFileName(
                    'WarehouseList',
                    p.customerName.trim().isEmpty ||
                            sanitizePrintFileName(p.customerName) == 'document'
                        ? (p.id.length > 8
                              ? p.id.substring(0, 8)
                              : p.id.isNotEmpty
                              ? p.id
                              : DateTime.now().millisecondsSinceEpoch
                                    .toString())
                        : p.customerName,
                  ),
                ),
              ),
              if (!_readOnly && (widget.canDeleteList ?? widget.canEdit))
                MoreMenuItem(
                  label: 'Delete list',
                  danger: true,
                  onTap: _deleteList,
                ),
            ],
          ),
        ],
      ),
      body: AppBackground(
        child: RefreshIndicator(
          onRefresh: () => refreshNow(context, _load),
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(14, 16, 14, 28),
            children: [
              _header(),
              const SizedBox(height: 14),
              if (_isLoading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 40),
                  child: Center(child: CupertinoActivityIndicator()),
                )
              else if (_error != null)
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    children: [
                      Text(
                        _error!,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: AppDesign.textSecondary,
                          fontSize: 13.5,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                      const SizedBox(height: 10),
                      BusyButton(
                        label: 'Try again',
                        style: BusyButtonStyle.outline,
                        onPressed: _load,
                      ),
                    ],
                  ),
                )
              else
                _table(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _statusChip() => switch (_status) {
    Picklist.statusCompleted => const StatusChip(
      'Done',
      tone: StatusTone.green,
    ),
    Picklist.statusPartial => const StatusChip(
      'Partly given',
      tone: StatusTone.blue,
    ),
    _ => const StatusChip('Waiting', tone: StatusTone.amber),
  };

  Widget _header() {
    final given = _items.where((i) => i.isFulfilled).length;
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SummaryRow(
            'Customer',
            widget.picklist.customerName.trim().isEmpty
                ? 'Store refill'
                : widget.picklist.customerName.trim(),
          ),
          SummaryRow('Date', formatAddisDateTime(widget.picklist.createdAt)),
          SummaryRow('Items given', '$given of ${_items.length}'),
        ],
      ),
    );
  }

  Widget _rowMenu(PicklistItem item) {
    final left = item.requestedQty - item.takenQty;
    final items = <MoreMenuItem>[
      if (!_readOnly && widget.canTake && left > 0)
        MoreMenuItem(label: 'Give…', onTap: () => _give(item)),
      if (widget.canUndoGive && item.takenQty > 0)
        MoreMenuItem(label: 'Undo give', onTap: () => _undoGive(item)),
      if (!_readOnly && widget.canEdit && widget.onEditSale != null)
        MoreMenuItem(label: 'Edit the sale', onTap: _editSale),
      if (!_readOnly && (widget.canDeleteList ?? widget.canEdit))
        MoreMenuItem(
          label: 'Delete entry',
          danger: true,
          onTap: () => _deleteItem(item),
        ),
    ];
    if (items.isEmpty) return const SizedBox(width: 34);
    return MoreMenu(tooltip: 'Row options', items: items);
  }

  String _qty(String n, String? unit) =>
      (unit == null || unit.isEmpty) ? n : '$n $unit';

  Widget _giveCell(PicklistItem item, {Key? key}) {
    final left = item.requestedQty - item.takenQty;
    if (_readOnly || !widget.canTake || left <= 0) {
      return const SizedBox(width: 70);
    }
    return GiveButton(
      key: key ?? ValueKey('give_${item.id}'),
      onTap: () => _give(item),
    );
  }  Widget _table() {
    return LinesTable(
      rowCount: _items.length,
      emptyText: 'No items on this list',
      columns: [
        const LinesTableColumn('Item', flex: 5),
        const LinesTableColumn('Ordered', width: 100, align: TextAlign.right),
        const LinesTableColumn('Given', width: 90, align: TextAlign.right),
        const LinesTableColumn('Left', width: 90, align: TextAlign.right),
        const LinesTableColumn('', width: 70),
        const LinesTableColumn('', width: 36),
      ],
      cells: (i) {
        final item = _items[i];
        final left = item.requestedQty - item.takenQty;
        return [
          LineItemCell(
            item.productName,
            sub: item.isFulfilled
                ? 'Done ✓'
                : '${item.formatQty(left)} left',
            subColor: item.isFulfilled ? AppDesign.amountGreen : null,
          ),
          LineAmountCell(_qty(item.formatQty(item.requestedQty), item.unit), bold: false),
          LineAmountCell(
            item.formatQty(item.takenQty),
            color: item.isFulfilled ? AppDesign.amountGreen : null,
          ),
          LineAmountCell(
            item.formatQty(left),
            color: left == 0 ? AppDesign.amountGreen : null,
          ),
          _giveCell(item),
          _rowMenu(item),
        ];
      },
      phoneRow: (i) {
        final item = _items[i];
        final left = item.requestedQty - item.takenQty;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: LineItemCell(
                '${i + 1}. ${item.productName}',
                sub:
                    '${item.formatQty(item.takenQty)} of ${_qty(item.formatQty(item.requestedQty), item.unit)} '
                    'given'
                    '${left > 0 && !item.isFulfilled ? ' · ${item.formatQty(left)} left' : ''}',
                subColor: item.isFulfilled ? AppDesign.amountGreen : null,
              ),
            ),
            _giveCell(item),
            _rowMenu(item),
          ],
        );
      },
    );
  }
}
