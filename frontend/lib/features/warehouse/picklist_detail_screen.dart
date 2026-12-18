import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart' show FilteringTextInputFormatter;
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../core/feedback/feedback.dart';
import '../../core/take/take_widgets.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import 'warehouse_shared.dart';

/// One warehouse list (Round 3, D5): header card with the customer, status
/// and money, then the items table (Item | Qty | Taken | Unit price | Total)
/// with a ⋮ per row: Take…, Edit entry, Delete entry. A COMPLETED list is
/// frozen so closed history can never be restated.
class PicklistDetailScreen extends StatefulWidget {
  final PicklistRepository repository;
  final Picklist picklist;

  /// Whether prices and the list total are shown.
  final bool showMoney;

  /// Edit / delete entries (warehouse tick or owner).
  final bool canEdit;

  /// Take quantities (fill tick, warehouse tick or owner).
  final bool canTake;

  const PicklistDetailScreen({
    super.key,
    required this.repository,
    required this.picklist,
    this.showMoney = false,
    this.canEdit = true,
    this.canTake = true,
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

  Future<void> _take(PicklistItem item) async {
    final left = item.requestedQty - item.takenQty;
    if (left <= 0) return;
    await showTakeQuantitySheet(
      context,
      title: 'Take ${item.productName}',
      unitLabel: item.unit ?? '',
      maxMilli: left * 1000,
      wholeOnly: true,
      onConfirm: (milli) async {
        final n = milli ~/ 1000;
        final ok = await runAction<bool>(
          context,
          action: () async {
            await widget.repository.updateItemQuantities(widget.picklist.id, [
              item.copyWith(
                takenQty: item.takenQty + n,
                updatedAt: DateTime.now(),
              ),
            ]);
            return true;
          },
          successTitle: 'Taken',
          successDetail: (_) =>
              '${item.productName} $n ${item.unit ?? ''}'.trim(),
          failTitle: 'Not taken',
        );
        return ok == true;
      },
    );
    _changed = true;
    if (mounted) await _load();
  }

  Future<void> _editItem(PicklistItem item) async {
    if (_readOnly) return;
    final result = await showDialog<_EditItemResult>(
      context: context,
      builder: (_) => _EditItemDialog(item: item),
    );
    if (result == null || !mounted) return;
    final ok = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.updatePicklistItem(
          PicklistItem(
            id: item.id,
            picklistId: item.picklistId,
            productName: result.productName,
            requestedQty: result.requestedQty,
            takenQty: item.takenQty,
            unit: result.unit,
            unitPriceMinorUnits: result.unitPriceMinorUnits,
            lineTotalMinorUnits:
                result.unitPriceMinorUnits * result.requestedQty,
            pickupMilliunits: item.pickupMilliunits,
            pickupStoreId: item.pickupStoreId,
            updatedAt: DateTime.now(),
          ),
        );
        return true;
      },
      successTitle: 'Entry saved',
      successDetail: (_) => result.productName,
      failTitle: 'Entry not saved',
    );
    if (ok == true) {
      _changed = true;
      await _load();
    }
  }

  /// Soft-deletes one line. Deleting the last line also removes the header,
  /// so the screen pops and the queue refreshes.
  Future<void> _deleteItem(PicklistItem item) async {
    if (_readOnly) return;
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

  @override
  Widget build(BuildContext context) {
    final p = widget.picklist;
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: p.customerName.trim().isEmpty ? 'Store refill' : p.customerName,
        chips: [_statusChip()],
        onBack: () => Navigator.of(context).pop(_changed ? true : null),
      ),
      body: AppBackground(
        child: RefreshIndicator(
          onRefresh: _load,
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
      'Partly taken',
      tone: StatusTone.blue,
    ),
    _ => const StatusChip('Waiting', tone: StatusTone.amber),
  };

  Widget _header() {
    final picked = _items.where((i) => i.isFulfilled).length;
    final total = _items.fold<int>(0, (s, i) => s + i.lineTotalMinorUnits);
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SummaryRow('Date', formatAddisDateTime(widget.picklist.createdAt)),
          SummaryRow('Items taken', '$picked of ${_items.length}'),
          if (widget.showMoney) ...[
            const KitDivider(),
            SummaryRow(
              'Total',
              MoneyUtils.formatBr(total),
              big: true,
              tone: SummaryTone.green,
            ),
          ],
        ],
      ),
    );
  }

  Widget _rowMenu(PicklistItem item) {
    final left = item.requestedQty - item.takenQty;
    final items = <MoreMenuItem>[
      if (!_readOnly && widget.canTake && left > 0)
        MoreMenuItem(label: 'Take…', onTap: () => _take(item)),
      if (!_readOnly && widget.canEdit)
        MoreMenuItem(label: 'Edit entry', onTap: () => _editItem(item)),
      if (!_readOnly && widget.canEdit)
        MoreMenuItem(
          label: 'Delete entry',
          danger: true,
          onTap: () => _deleteItem(item),
        ),
    ];
    if (items.isEmpty) return const SizedBox(width: 34);
    return MoreMenu(items: items);
  }

  String _qty(int n, String? unit) =>
      (unit == null || unit.isEmpty) ? '$n' : '$n $unit';

  Widget _table() {
    final money = widget.showMoney;
    return LinesTable(
      rowCount: _items.length,
      emptyText: 'No items on this list',
      columns: [
        const LinesTableColumn('Item', flex: 5),
        const LinesTableColumn('Qty', width: 100, align: TextAlign.right),
        const LinesTableColumn('Taken', width: 100, align: TextAlign.right),
        if (money)
          const LinesTableColumn(
            'Unit price',
            width: 110,
            align: TextAlign.right,
          ),
        if (money)
          const LinesTableColumn('Total', flex: 2, align: TextAlign.right),
        const LinesTableColumn('', width: 36),
      ],
      cells: (i) {
        final item = _items[i];
        return [
          LineItemCell(
            item.productName,
            sub: item.isFulfilled
                ? 'Done ✓'
                : '${item.requestedQty - item.takenQty} left',
            subColor: item.isFulfilled ? AppDesign.amountGreen : null,
          ),
          LineAmountCell(_qty(item.requestedQty, item.unit), bold: false),
          LineAmountCell(
            '${item.takenQty}',
            color: item.isFulfilled ? AppDesign.amountGreen : null,
          ),
          if (money)
            LineAmountCell(formatMoney(item.unitPriceMinorUnits), bold: false),
          if (money) LineAmountCell(formatMoney(item.lineTotalMinorUnits)),
          _rowMenu(item),
        ];
      },
      phoneRow: (i) {
        final item = _items[i];
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: LineItemCell(
                '${i + 1}. ${item.productName}',
                sub:
                    '${item.takenQty} of ${_qty(item.requestedQty, item.unit)} '
                    'taken'
                    '${money ? ' · ${formatMoney(item.unitPriceMinorUnits)} each' : ''}',
                subColor: item.isFulfilled ? AppDesign.amountGreen : null,
              ),
            ),
            if (money) LineAmountCell(formatMoney(item.lineTotalMinorUnits)),
            _rowMenu(item),
          ],
        );
      },
    );
  }
}

class _EditItemResult {
  final String productName;
  final int requestedQty;
  final String? unit;
  final int unitPriceMinorUnits;

  const _EditItemResult({
    required this.productName,
    required this.requestedQty,
    required this.unit,
    required this.unitPriceMinorUnits,
  });
}

class _EditItemDialog extends StatefulWidget {
  final PicklistItem item;

  const _EditItemDialog({required this.item});

  @override
  State<_EditItemDialog> createState() => _EditItemDialogState();
}

class _EditItemDialogState extends State<_EditItemDialog> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _name;
  late final TextEditingController _qty;
  late final TextEditingController _price;
  late String _unit;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: widget.item.productName);
    _qty = TextEditingController(text: widget.item.requestedQty.toString());
    _price = TextEditingController(
      text: MoneyUtils.minorUnitsToString(widget.item.unitPriceMinorUnits),
    );
    _unit = widget.item.unit ?? '';
  }

  @override
  void dispose() {
    _name.dispose();
    _qty.dispose();
    _price.dispose();
    super.dispose();
  }

  void _save() {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final qty = int.tryParse(_qty.text.trim()) ?? 0;
    final unit = _unit.trim();
    Navigator.of(context).pop(
      _EditItemResult(
        productName: _name.text.trim(),
        requestedQty: qty,
        unit: unit.isEmpty ? null : unit,
        unitPriceMinorUnits: MoneyUtils.stringToMinorUnits(_price.text) ?? 0,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final unitOptions = <String>[
      '',
      ...kPicklistUnits,
      if (_unit.isNotEmpty && !kPicklistUnits.contains(_unit)) _unit,
    ];
    return AlertDialog(
      title: const Text('Edit entry'),
      content: Form(
        key: _formKey,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                controller: _name,
                textCapitalization: TextCapitalization.words,
                decoration: const InputDecoration(
                  labelText: 'Product name',
                  border: OutlineInputBorder(),
                ),
                validator: (value) => (value == null || value.trim().isEmpty)
                    ? 'Product name is required.'
                    : null,
              ),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 3,
                    child: TextFormField(
                      controller: _qty,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: const InputDecoration(
                        labelText: 'Qty',
                        border: OutlineInputBorder(),
                      ),
                      validator: (value) {
                        final qty = int.tryParse(value?.trim() ?? '');
                        return (qty == null || qty <= 0) ? 'Qty?' : null;
                      },
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 4,
                    child: AppDropdownField<String>(
                      value: _unit,
                      hint: 'Unit',
                      options: [
                        for (final unit in unitOptions)
                          AnchoredOption(
                            value: unit,
                            title: unit.isEmpty ? '—' : unit,
                          ),
                      ],
                      onChanged: (value) => setState(() => _unit = value ?? ''),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _price,
                keyboardType: TextInputType.number,
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                ],
                decoration: const InputDecoration(
                  labelText: 'Unit price (Br)',
                  border: OutlineInputBorder(),
                ),
                validator: (value) {
                  final text = value?.trim() ?? '';
                  if (text.isEmpty) return null;
                  return MoneyUtils.stringToMinorUnits(text) == null
                      ? 'Enter a valid price.'
                      : null;
                },
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}
