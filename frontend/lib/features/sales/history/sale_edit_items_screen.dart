import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../../core/feedback/feedback.dart';
import '../../../core/pickers/pickers.dart';
import '../../../core/theme/app_design.dart';
import '../../../core/theme/ui_kit/ui_kit.dart';
import 'sale_edit_flows.dart';
import 'sale_history_source.dart';

class _EditRow {
  final PosInventoryProductMatch match;
  int? unitIndex;
  final TextEditingController qty;
  final TextEditingController price;

  /// The original line (null for an item added in this edit).
  final SaleItem? original;
  final int? originalUnitIndex;

  _EditRow({
    required this.match,
    required this.unitIndex,
    required String qtyText,
    required String priceText,
    this.original,
    int? originalUnitIndex,
  }) : qty = TextEditingController(text: qtyText),
       price = TextEditingController(text: priceText),
       originalUnitIndex = originalUnitIndex ?? unitIndex;

  final qtyFocus = FocusNode();

  Product get product => match.product;

  int? get qtyMilli => MoneyUtils.stringToMilliunits(qty.text.trim());
  int? get priceMinor => MoneyUtils.stringToMinorUnits(price.text.trim());

  int? get total {
    final q = qtyMilli;
    final p = priceMinor;
    if (q == null || q <= 0 || p == null || p < 0) return null;
    return MoneyUtils.tryLineTotalMinorUnits(p, q);
  }

  bool get qtyChanged =>
      original == null ||
      qtyMilli != original!.billingQuantityMilliunits ||
      unitIndex != originalUnitIndex;

  bool get priceChanged =>
      original == null || priceMinor != original!.unitPriceSnapshotMinorUnits;

  /// Smallest-unit milliunits this row takes from stock.
  int get baseMilli {
    final q = qtyMilli ?? 0;
    final factor = product.unitFactorMilliunitsAt(unitIndex ?? 0);
    return (q * factor + 500) ~/ 1000;
  }

  void dispose() {
    qty.dispose();
    price.dispose();
    qtyFocus.dispose();
  }
}

/// Edit items: the POS table for an existing sale.
/// Changed cells get an amber border and "was X" under the total. Save opens
/// Edit payments prefilled when the total changed, and both are saved as ONE
/// editSale call (kind ITEMS). Pops true when saved.
class SaleEditItemsScreen extends StatefulWidget {
  final Sale sale;
  final SaleScreensDeps deps;

  const SaleEditItemsScreen({
    super.key,
    required this.sale,
    required this.deps,
  });

  @override
  State<SaleEditItemsScreen> createState() => _SaleEditItemsScreenState();
}

class _SaleEditItemsScreenState extends State<SaleEditItemsScreen> {
  final List<_EditRow> _rows = [];
  final _searchFocus = FocusNode();
  final Map<String, int> _oldBaseByProduct = {};
  bool _loading = true;
  String? _loadError;
  String? _storeId;
  String _storeName = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final r in _rows) {
      r.dispose();
    }
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final inventory = widget.deps.inventory;
    if (inventory == null) {
      setState(() {
        _loading = false;
        _loadError = 'Editing is not available on this device.';
      });
      return;
    }
    try {
      final resolved = await resolveSaleLines(inventory, widget.sale);
      if (!mounted) return;
      setState(() {
        for (final r in resolved) {
          _rows.add(
            _EditRow(
              match: r.match,
              unitIndex: r.unitIndex,
              qtyText: MoneyUtils.milliunitsToString(
                r.item.billingQuantityMilliunits ?? 0,
              ),
              priceText: MoneyUtils.minorUnitsToString(
                r.item.unitPriceSnapshotMinorUnits,
              ),
              original: r.item,
            ),
          );
          _oldBaseByProduct[r.item.productId] =
              (_oldBaseByProduct[r.item.productId] ?? 0) +
              CollectLaterMath.lineOutMilliunits(
                billingQuantityMilliunits: r.item.billingQuantityMilliunits,
                unitFactorMilliunits: r.item.unitFactorMilliunits,
              );
          _storeId ??= r.match.storeId;
          if (_storeName.isEmpty) _storeName = r.match.storeName;
        }
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = friendlyError(error);
      });
    }
  }

  int get _newTotal {
    var sum = 0;
    for (final r in _rows) {
      sum += r.total ?? 0;
    }
    return sum;
  }

  /// Null when the table can be saved, else the plain reason.
  String? get _problem {
    if (_rows.isEmpty) return 'Keep at least one item, or void the sale.';
    final base = <String, int>{};
    for (final r in _rows) {
      if (r.unitIndex == null) return 'Pick the unit of ${r.product.name} to go on.';
      if (r.qtyMilli == null || r.qtyMilli! <= 0) {
        return 'Enter a quantity greater than zero for ${r.product.name}.';
      }
      if (r.priceMinor == null) {
        return 'Enter a valid unit price for ${r.product.name}.';
      }
      base[r.product.id] = (base[r.product.id] ?? 0) + r.baseMilli;
    }
    for (final r in _rows) {
      final extra =
          (base[r.product.id] ?? 0) - (_oldBaseByProduct[r.product.id] ?? 0);
      if (extra > r.match.onHandMilliunits) {
        return 'Only ${r.product.formatStockBreakdown(r.match.onHandMilliunits)} '
            'more of ${r.product.name} in $_storeName.';
      }
    }
    return null;
  }

  bool get _changed {
    if (_rows.length != widget.sale.items.length) return true;
    return _rows.any((r) => r.qtyChanged || r.priceChanged);
  }

  Future<List<ItemSearchResult<PosInventoryProductMatch>>> _search(
    String query,
  ) async {
    final storeId = _storeId;
    final inventory = widget.deps.inventory;
    if (storeId == null || inventory == null) return const [];
    final matches = await inventory.searchProducts(
      storeId: storeId,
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
              'in ${m.storeName}',
          trailing: formatMoney(m.product.priceForUnitIndex(0)),
        ),
    ];
  }

  void _add(PosInventoryProductMatch match) {
    for (final r in _rows) {
      if (r.product.id == match.product.id) {
        final q = r.qtyMilli ?? 0;
        setState(() => r.qty.text = MoneyUtils.milliunitsToString(q + 1000));
        return;
      }
    }
    setState(() {
      _rows.add(
        _EditRow(
          match: match,
          unitIndex: match.product.unitOptionCount == 1 ? 0 : null,
          qtyText: '1',
          priceText: match.product.unitOptionCount == 1 ? MoneyUtils.minorUnitsToString(
            match.product.priceForUnitIndex(0),
          ) : '',
        ),
      );
    });
    if (isPhone(context)) _rows.last.qtyFocus.requestFocus();
  }

  Future<void> _save() async {
    if (_problem != null || !_changed) return;
    final lines = [
      for (final r in _rows)
        SaleEditLine(
          productId: r.product.id,
          unitIndex: r.unitIndex!,
          quantityMilliunits: r.qtyMilli!,
          unitPriceMinorUnits: r.priceMinor!,
        ),
    ];
    final total = _newTotal;
    if (total == widget.sale.totalMinorUnits) {
      final edit = SaleEdit(
              saleId: widget.sale.id,
              expectedRevision: widget.sale.editCount,
              newLines: lines,
              newPayments: saleSplit(widget.sale),
              kind: 'ITEMS',
            );
      final ok = await runAction<bool>(
        context,
        action: () async {
          await widget.deps.sales.editSale(
            edit,
            userId: widget.deps.currentUser.id,
          );
          return true;
        },
        successTitle: 'Sale updated',
        successDetail: (_) => widget.sale.receiptNumber,
        failTitle: 'Sale not updated',
        instead: (e) => askForEdit(
          context,
          e,
          widget.sale,
          edit,
          widget.deps.currentUser.id,
        ),
      );
      if (ok == true) {
        widget.deps.onChanged?.call();
        if (mounted) Navigator.of(context).pop(true);
      }
      return;
    }
    final saved = await showEditPaymentsDialog(
      context,
      deps: widget.deps,
      sale: widget.sale,
      newLines: lines,
      newTotal: total,
      kind: 'ITEMS',
    );
    if (saved && mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final problem = _loading ? null : _problem;
    final canSave = !_loading && problem == null && _changed;
    final buttons = [
      BusyButton(
        label: 'Cancel',
        style: BusyButtonStyle.outline,
        onPressed: () async => Navigator.of(context).pop(false),
      ),
      BusyButton(
        key: const Key('edit_items_save'),
        label: 'Save changes',
        onPressed: canSave ? _save : null,
      ),
    ];
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Edit items',
        chips: [
          StatusChip(widget.sale.receiptNumber, tone: StatusTone.blue),
          const StatusChip('Will be tagged Edited', tone: StatusTone.amber),
        ],
        actions: [
          if (!isPhone(context)) ...buttons,
        ],
      ),
      bottomNavigationBar: PhoneActionBar.of(context, buttons),
      body: AppBackground(
        child: Column(
          children: [
            Expanded(child: _body(problem)),
            PhoneEntryBar(
              count: _rows.length,
              totalMinorUnits: _newTotal,
              search: _searchFocus,
            ),
          ],
        ),
      ),
    );
  }

  Widget _body(String? problem) {
    if (_loading) return const Center(child: CupertinoActivityIndicator());
    if (_loadError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            _loadError!,
            textAlign: TextAlign.center,
            style: TextStyle(color: AppDesign.amountRed, fontSize: 13.5),
          ),
        ),
      );
    }
    final oldTotal = widget.sale.totalMinorUnits;
    final newTotal = _newTotal;
    final diff = newTotal - oldTotal;
    return EditorLayout(
      main: [_table()],
      side: [
        KitCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SummaryRow('Old total', formatMoney(oldTotal)),
              SummaryRow('New total', formatMoney(newTotal), bold: true),
              const KitDivider(),
              if (diff > 0)
                SummaryRow(
                  'Customer owes more',
                  MoneyUtils.formatBr(diff),
                  big: true,
                  tone: SummaryTone.amber,
                )
              else if (diff < 0)
                SummaryRow(
                  'Give back',
                  MoneyUtils.formatBr(-diff),
                  big: true,
                  tone: SummaryTone.green,
                )
              else
                const SummaryRow('Total unchanged', ''),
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
          ),
        ),
      ],
    );
  }

  Widget _table() {
    final search = ItemSearchRow<PosInventoryProductMatch>(
      focusNode: _searchFocus,
      hint: 'Add another item',
      search: _search,
      onPicked: _add,
    );
    if (isPhone(context)) {
      return PhoneLines(
        lines: [
          for (var i = 0; i < _rows.length; i++) _row(i, _rows[i], true),
        ],
        search: search,
      );
    }
    return KitCard(
      padding: EdgeInsets.zero,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final phone = constraints.maxWidth < 640;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!phone)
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
                        child: KitHeadCell(
                          'Unit price',
                          align: TextAlign.right,
                        ),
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
              for (var i = 0; i < _rows.length; i++) _row(i, _rows[i], phone),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                child: search,
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _row(int index, _EditRow r, bool phone) {
    final changed = r.qtyChanged || r.priceChanged;
    final total = r.total;
    final was = r.original?.lineTotalMinorUnits;
    final unitOptions = [
      for (var i = 0; i < r.product.unitOptionCount; i++)
        KitOption(
          i,
          r.product.unitLabelAt(i),
          sub: isPhone(context)
              ? formatMoney(r.product.priceForUnitIndex(i))
              : null,
        ),
    ];
    void setUnit(int i) => setState(() {
      r.unitIndex = i;
      r.price.text = MoneyUtils.minorUnitsToString(
        r.product.priceForUnitIndex(i),
      );
    });
    final unitSelect = KitSelect<int>(
      value: r.unitIndex,
      hint: 'Pick unit',
      options: unitOptions,
      onChanged: r.product.unitOptionCount <= 1 ? null : setUnit,
    );
    final toSearch = isPhone(context)
        ? (String _) => _searchFocus.requestFocus()
        : null;
    final qty = KitTextField(
      controller: r.qty,
      focusNode: r.qtyFocus,
      onSubmitted: toSearch,
      numeric: true,
      alignRight: true,
      highlight: r.original != null && r.qtyChanged,
      onChanged: (_) => setState(() {}),
    );
    final price = KitTextField(
      controller: r.price,
      onSubmitted: toSearch,
      hint: '–',
      enabled: r.unitIndex != null,
      numeric: true,
      alignRight: true,
      highlight: r.original != null && r.priceChanged,
      onChanged: (_) => setState(() {}),
    );
    final totalCol = Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          total == null ? '–' : formatMoney(total),
          style: AppDesign.data(
            fontSize: 13.5,
            weight: FontWeight.w700,
            color: AppDesign.textStrong,
          ),
        ),
        if (changed && was != null && was != total)
          Text(
            'was ${formatMoney(was)}',
            style: TextStyle(
              color: AppDesign.amountAmber,
              fontSize: 11,
              fontFamily: AppDesign.fontBody,
            ),
          ),
      ],
    );
    final name = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          r.product.name,
          softWrap: true,
          style: TextStyle(
            color: AppDesign.textStrong,
            fontSize: 13.5,
            fontWeight: FontWeight.w700,
            fontFamily: AppDesign.fontBody,
          ),
        ),
        if (r.unitIndex == null)
          Text('Pick the unit of ${r.product.name} to go on.',
            style: TextStyle(color: AppDesign.amountAmber)),
        Text(
          '${r.product.formatStockBreakdown(r.match.onHandMilliunits)} '
          'in ${r.match.storeName}',
          softWrap: true,
          style: TextStyle(
            color: AppDesign.textMuted,
            fontSize: 11.5,
            fontFamily: AppDesign.fontBody,
          ),
        ),
      ],
    );
    final remove = RemoveRowButton(
      tooltip: 'Remove ${r.product.name}',
      onTap: () => setState(() {
        _rows.remove(r);
        r.dispose();
      }),
    );
    if (isPhone(context)) {
      return PhoneLine(
        key: ObjectKey(r),
        number: index + 1,
        name: r.product.name,
        detail: changed && was != null && was != total
            ? 'was ${formatMoney(was)}'
            : '',
        stock:
            '${r.product.formatStockBreakdown(r.match.onHandMilliunits)} '
            'in ${r.match.storeName}',
        warning: r.unitIndex == null
            ? 'Pick the unit of ${r.product.name} to go on.'
            : r.qty.text.trim().isEmpty
            ? 'Enter a quantity'
            : null,
        choices: r.unitIndex == null ? unitOptions : const [],
        onChoose: setUnit,
        unit: unitSelect,
        qty: qty,
        price: price,
        total: total == null ? '–' : formatMoney(total),
        trailing: remove,
      );
    }
    return Container(
      decoration: BoxDecoration(
        color: changed && r.original != null
            ? AppDesign.chipAmberFill.withValues(alpha: 0.35)
            : null,
        border: Border(bottom: BorderSide(color: AppDesign.hairline)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: phone
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(child: name),
                    totalCol,
                    const SizedBox(width: 8),
                    remove,
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(child: unitSelect),
                    const SizedBox(width: 8),
                    Expanded(child: qty),
                    const SizedBox(width: 8),
                    Expanded(child: price),
                  ],
                ),
              ],
            )
          : Row(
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
                Expanded(flex: 5, child: name),
                const SizedBox(width: 8),
                SizedBox(width: 118, child: unitSelect),
                const SizedBox(width: 8),
                SizedBox(width: 90, child: qty),
                const SizedBox(width: 8),
                SizedBox(width: 120, child: price),
                const SizedBox(width: 8),
                Expanded(flex: 3, child: totalCol),
                const SizedBox(width: 10),
                remove,
              ],
            ),
    );
  }
}
