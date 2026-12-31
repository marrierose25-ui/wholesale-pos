import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../../core/shell/refresh.dart';
import '../../core/theme/app_design.dart';
import '../../core/utils/date_formatter.dart';

import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import '../../core/requests/requests.dart';

/// Stock operations hub: adjustments, transfers, stocktakes and the movement
/// ledger. Every write goes through [StockOperationsRepository] — the UI
/// never touches stock directly — and every posting is atomic and
/// offline-first, so a failure surfaces as an error, never a partial result.
class StockOperationsScreen extends StatefulWidget {
  final StockOperationsRepository repository;
  final InventoryRepository inventoryRepository;
  final User currentUser;

  /// Fired after a successful posting so the shell can nudge sync + refresh
  /// the inventory tab.
  final VoidCallback? onDataChanged;

  const StockOperationsScreen({
    super.key,
    required this.repository,
    required this.inventoryRepository,
    required this.currentUser,
    this.onDataChanged,
  });

  @override
  State<StockOperationsScreen> createState() => _StockOperationsScreenState();
}

enum _Tab { adjust, transfer, stocktake, history }

const _tabNames = {
  _Tab.transfer: 'Transfer',
  _Tab.adjust: 'Adjust',
  _Tab.stocktake: 'Stocktake',
  _Tab.history: 'History',
};

class _StockOperationsScreenState extends State<StockOperationsScreen> {
  bool _may(String action) =>
      widget.currentUser.mayDo(action) || widget.currentUser.mayAsk(action);

  late final List<_Tab> _tabs = [
    if (_may('stock_move')) _Tab.transfer,
    if (_may('stock_raise') || _may('stock_lower')) _Tab.adjust,
    if (_may('stocktake')) _Tab.stocktake,
    _Tab.history,
  ];
  late _Tab _tab = _tabs.first;
  final _historyKey = GlobalKey<_HistoryTabState>();
  late Future<_OpsData> _future;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<_OpsData> _load() async {
    final results = await Future.wait([
      widget.inventoryRepository.getStores(),
      widget.inventoryRepository.getInventory(),
    ]);
    return _OpsData(
      stores: results[0] as List<Store>,
      items: results[1] as List<InventoryItem>,
    );
  }

  void _refresh() {
    final future = _load();
    setState(() {
      _future = future;
    });
  }

  String _storeName(_OpsData data, String id) {
    for (final s in data.stores) {
      if (s.id == id) return s.name;
    }
    return id;
  }

  String _productName(_OpsData data, String id) {
    for (final i in data.items) {
      if (i.product.id == id) return i.product.name;
    }
    return id;
  }

  /// Stock on hand of [productId] at [storeId], or null when unstocked.
  int? _onHand(_OpsData data, String storeId, String productId) {
    for (final i in data.items) {
      if (i.product.id != productId) continue;
      for (final s in i.stocks) {
        if (s.storeId == storeId) return s.onHandMilliunits;
      }
      return null;
    }
    return null;
  }

  Future<void> _run(
    Future<void> Function() action,
    String success, {
    Future<bool> Function(Object error)? instead,
  }) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      widget.onDataChanged?.call();
      _refresh();
      if (mounted) await showResult(context, ok: true, title: success);
    } catch (e) {
      if (instead != null && await instead(e)) return;
      if (mounted) {
        await showResult(
          context,
          ok: false,
          title: 'Not posted',
          detail: friendlyError(e),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppTopBar(
        title: 'Stock operations',
        backTooltip: 'Back to Inventory',
        // The other tabs are forms: reading again would empty them.
        actions: [
          if (_tab == _Tab.history)
            RefreshButton(
              onRefresh: () async => _historyKey.currentState?._reload(),
            ),
        ],
      ),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AppPillBar(
              key: const ValueKey('stock_ops_tabs'),
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              items: [for (final t in _tabs) AppPillItem(_tabNames[t]!)],
              selectedIndex: _tabs.indexOf(_tab),
              onSelect: (i) => setState(() => _tab = _tabs[i]),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: FutureBuilder<_OpsData>(
                future: _future,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const Center(child: CupertinoActivityIndicator());
                  }
                  if (snapshot.hasError) {
                    return Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          friendlyError(snapshot.error!),
                          textAlign: TextAlign.center,
                          style: TextStyle(color: AppDesign.danger),
                        ),
                      ),
                    );
                  }
                  final data = snapshot.data!;
                  return switch (_tab) {
                    _Tab.adjust => _AdjustTab(
                      data: data,
                      canRaise: _may('stock_raise'),
                      canLower: _may('stock_lower'),
                      asksToLower: widget.currentUser.mayAsk('stock_lower'),
                      busy: _busy,
                      storeName: (id) => _storeName(data, id),
                      productName: (id) => _productName(data, id),
                      onHand: (s, p) => _onHand(data, s, p),
                      onSubmit: (storeId, productId, delta, reason, notes) =>
                          _run(
                            () => widget.repository
                                .postAdjustment(
                                  storeId: storeId,
                                  productId: productId,
                                  deltaMilliunits: delta,
                                  reason: reason.isEmpty ? null : reason,
                                  userId: widget.currentUser.id,
                                )
                                .then((_) {}),
                            'Stock adjusted.',
                            instead: (e) => offerToAsk(
                              context,
                              e,
                              action: 'stock_lower',
                              targetId: productId,
                              wanted: stockAdjustBody(
                                storeId: storeId,
                                productId: productId,
                                deltaMilliunits: delta,
                                reason: reason.isEmpty ? null : reason,
                              ),
                              line:
                                  'Lower the stock of '
                                  '${_productName(data, productId)}',
                              userId: widget.currentUser.id,
                            ),
                          ),
                    ),
                    _Tab.transfer => _TransferTab(
                      data: data,
                      busy: _busy,
                      storeName: (id) => _storeName(data, id),
                      productName: (id) => _productName(data, id),
                      onHand: (s, p) => _onHand(data, s, p),
                      onSubmit: (from, to, product, qty, reason) => _run(
                        () => widget.repository
                            .transfer(
                              fromStoreId: from,
                              toStoreId: to,
                              productId: product,
                              quantityMilliunits: qty,
                              reason: reason.isEmpty ? null : reason,
                              userId: widget.currentUser.id,
                            )
                            .then((_) {}),
                        'Transfer posted.',
                      ),
                    ),
                    _Tab.stocktake => _StocktakeTab(
                      data: data,
                      busy: _busy,
                      repository: widget.repository,
                      userId: widget.currentUser.id,
                      storeName: (id) => _storeName(data, id),
                      productName: (id) => _productName(data, id),
                      onHand: (s, p) => _onHand(data, s, p),
                      onChanged: () {
                        widget.onDataChanged?.call();
                        _refresh();
                      },
                    ),
                    _Tab.history => _HistoryTab(
                      key: _historyKey,
                      data: data,
                      repository: widget.repository,
                      storeName: (id) => _storeName(data, id),
                      productName: (id) => _productName(data, id),
                      userId: widget.currentUser.id,
                      onChanged: () {
                        widget.onDataChanged?.call();
                        _refresh();
                      },
                    ),
                  };
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _OpsData {
  final List<Store> stores;
  final List<InventoryItem> items;
  const _OpsData({required this.stores, required this.items});
}

/// Product lookup for unit-aware quantity labels.
Product? _findProduct(_OpsData data, String? id) {
  if (id == null) return null;
  for (final i in data.items) {
    if (i.product.id == id) return i.product;
  }
  return null;
}

/// Stored quantities are smallest-unit milliunits; render them broken
/// down across the product's unit chain ("1 Carton + 3 Piece").
String _stockText(_OpsData data, String? productId, int milliunits) {
  final p = _findProduct(data, productId);
  if (p == null || p.unit.isEmpty) {
    return MoneyUtils.milliunitsToString(milliunits);
  }
  return p.formatStockBreakdown(milliunits);
}

/// Effective entry-unit index for [product]: the picker choice, or the
/// biggest unit when the operator never touched the picker.
int _entryUnitIndex(Product? product, int? selected) {
  final count = product?.unitOptionCount ?? 1;
  if (count <= 1) return 0;
  return (selected ?? 0).clamp(0, count - 1);
}

/// Converts a quantity typed in unit [unitIndex] of [product] into
/// smallest-unit stock milliunits (same half-up chain math as sales).
int _stockMilliunitsForEntry(
  Product product,
  int enteredMilliunits,
  int unitIndex,
) =>
    (enteredMilliunits * product.unitFactorMilliunitsAt(unitIndex) + 500) ~/
    1000;

/// " (Carton)"-style suffix for the unit the operator picked.
String _entryUnitSuffix(Product? product, int unitIndex) {
  if (product == null || product.unitOptionCount <= 1) return '';
  return ' (${product.unitLabelAt(unitIndex)})';
}

/// Compact unit picker shown only for multi-unit products.
Widget _unitPicker({
  required Product? product,
  required int unitIndex,
  required ValueChanged<int> onSelected,
}) {
  if (product == null || product.unitOptionCount <= 1) {
    return const SizedBox.shrink();
  }
  return Padding(
    padding: const EdgeInsets.only(top: 10),
    child: AppDropdownField<int>(
      value: unitIndex,
      hint: 'Entry unit',
      options: [
        for (var i = 0; i < product.unitOptionCount; i++)
          AnchoredOption(value: i, title: product.unitLabelAt(i)),
      ],
      onChanged: (v) {
        if (v != null) onSelected(v);
      },
    ),
  );
}

/// Shared dropdown row styling.
class _FieldLabel extends StatelessWidget {
  final String text;
  const _FieldLabel(this.text);
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Text(
      text,
      style: TextStyle(
        color: AppDesign.textLo,
        fontSize: 12,
        fontWeight: FontWeight.w600,
      ),
    ),
  );
}

InputDecoration _inputDecoration(String hint) => InputDecoration(
  hintText: hint,
  hintStyle: TextStyle(color: AppDesign.textLo.withValues(alpha: 0.5)),
  filled: true,
  fillColor: AppDesign.cardSoft,
  border: OutlineInputBorder(
    borderRadius: BorderRadius.circular(AppDesign.radiusCard),
    borderSide: BorderSide(color: AppDesign.stroke),
  ),
  enabledBorder: OutlineInputBorder(
    borderRadius: BorderRadius.circular(AppDesign.radiusCard),
    borderSide: BorderSide(color: AppDesign.stroke),
  ),
  focusedBorder: OutlineInputBorder(
    borderRadius: BorderRadius.circular(AppDesign.radiusCard),
    borderSide: BorderSide(color: AppDesign.accent),
  ),
);

class _AdjustTab extends StatefulWidget {
  final _OpsData data;
  final bool busy;
  final String Function(String) storeName;
  final String Function(String) productName;
  final int? Function(String, String) onHand;
  final Future<void> Function(
    String storeId,
    String productId,
    int deltaMilliunits,
    String reason,
    String notes,
  )
  onSubmit;

  final bool canRaise;
  final bool canLower;
  final bool asksToLower;

  const _AdjustTab({
    required this.canRaise,
    required this.canLower,
    required this.asksToLower,
    required this.data,
    required this.busy,
    required this.storeName,
    required this.productName,
    required this.onHand,
    required this.onSubmit,
  });

  @override
  State<_AdjustTab> createState() => _AdjustTabState();
}

class _AdjustTabState extends State<_AdjustTab> {
  String? _storeId;
  String? _productId;
  late bool _increase = widget.canRaise;
  int? _unitIndex;
  final _qty = TextEditingController();
  final _reason = TextEditingController();
  final _notes = TextEditingController();
  String? _error;

  /// Quick reasons keep the mandatory audit note fast to write; "Other"
  /// clears the field so the operator types their own.
  static const _reasonPresets = [
    'Damaged',
    'Expired',
    'Stock count',
    'Opening stock',
    'Other',
  ];

  @override
  void initState() {
    super.initState();
    // Rebuild on every keystroke so the after-stock preview stays live.
    _qty.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _qty.dispose();
    _reason.dispose();
    _notes.dispose();
    super.dispose();
  }

  /// Every catalogue product is adjustable at every store — including ones
  /// with no stock row yet, which is how opening stock gets added.
  List<InventoryItem> get _products => widget.data.items;

  Product? get _product => _findProduct(widget.data, _productId);

  int? get _onHandNow => _storeId == null || _productId == null
      ? null
      : widget.onHand(_storeId!, _productId!);

  /// Dropdown subtitle for a product at the selected store.
  String _onHandSubtitle(String storeId, String productId) {
    final h = widget.onHand(storeId, productId);
    return h == null
        ? 'Not stocked here'
        : 'On hand ${_stockText(widget.data, productId, h)}';
  }

  /// Live projection of the pending adjustment: signed stock delta and the
  /// resulting on-hand. Null until store, product and a positive quantity
  /// are all present.
  ({int delta, int after})? _preview() {
    final product = _product;
    if (_storeId == null || _productId == null || product == null) {
      return null;
    }
    final entered = MoneyUtils.stringToMilliunits(_qty.text.trim());
    if (entered == null || entered <= 0) return null;
    final qty = _stockMilliunitsForEntry(
      product,
      entered,
      _entryUnitIndex(product, _unitIndex),
    );
    final delta = _increase ? qty : -qty;
    return (delta: delta, after: (_onHandNow ?? 0) + delta);
  }

  Future<void> _submit() async {
    final entered = MoneyUtils.stringToMilliunits(_qty.text.trim());
    if (_storeId == null) return setState(() => _error = 'Pick a store.');
    if (_productId == null) return setState(() => _error = 'Pick a product.');
    final product = _product;
    if (product == null) {
      return setState(() => _error = 'Pick a product.');
    }
    if (entered == null || entered <= 0) {
      return setState(() => _error = 'Enter a quantity greater than zero.');
    }
    if (_reason.text.trim().isEmpty) {
      return setState(() => _error = 'A reason is required.');
    }
    final unitIndex = _entryUnitIndex(product, _unitIndex);
    final qty = _stockMilliunitsForEntry(product, entered, unitIndex);
    final delta = _increase ? qty : -qty;
    // A product with no stock row at this store has zero on hand.
    final available = _onHandNow ?? 0;
    if (delta < 0 && -delta > available) {
      return setState(() => _error = 'That would take stock below zero.');
    }
    setState(() => _error = null);
    await widget.onSubmit(
      _storeId!,
      _productId!,
      delta,
      _reason.text.trim(),
      _notes.text.trim(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final preview = _preview();
    final onHand = _onHandNow;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      children: [
        KitCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const KitLabel('Store'),
              KitSelect<String>(
                value: _storeId,
                hint: 'Select store',
                options: [
                  for (final s in widget.data.stores) KitOption(s.id, s.name),
                ],
                onChanged: (v) => setState(() {
                  _storeId = v;
                  _productId = null;
                  _unitIndex = null;
                }),
              ),
              const SizedBox(height: 14),
              const KitLabel('Product'),
              KitSelect<String>(
                value: _productId,
                hint: _storeId == null
                    ? 'Select store first'
                    : 'Select product',
                options: [
                  for (final i in _products)
                    KitOption(
                      i.product.id,
                      i.product.name,
                      sub: _storeId == null
                          ? null
                          : _onHandSubtitle(_storeId!, i.product.id),
                    ),
                ],
                onChanged: _storeId == null
                    ? null
                    : (v) => setState(() {
                        _productId = v;
                        _unitIndex = null;
                      }),
              ),
              if (onHand != null || preview != null) ...[
                const SizedBox(height: 10),
                _stockPreview(onHand, preview),
              ],
              const SizedBox(height: 14),
              const KitLabel('Direction'),
              Row(
                children: [
                  if (widget.canRaise)
                    Expanded(
                      child: _directionChip(
                        true,
                        'Increase',
                        CupertinoIcons.add,
                      ),
                    ),
                  if (widget.canRaise && widget.canLower)
                    const SizedBox(width: 10),
                  if (widget.canLower)
                    Expanded(
                      child: _directionChip(
                        false,
                        widget.asksToLower ? 'Ask to lower the stock' : 'Decrease',
                        CupertinoIcons.minus,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 14),
              KitLabel(
                'Quantity${_entryUnitSuffix(_product, _entryUnitIndex(_product, _unitIndex))}',
              ),
              KitTextField(controller: _qty, hint: 'e.g. 2.5', numeric: true),
              _unitPicker(
                product: _product,
                unitIndex: _entryUnitIndex(_product, _unitIndex),
                onSelected: (v) => setState(() => _unitIndex = v),
              ),
              const SizedBox(height: 14),
              const KitLabel('Reason *'),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final preset in _reasonPresets)
                    Pressable(
                      onTap: () => setState(() {
                        _reason.text = preset == 'Other' ? '' : preset;
                      }),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(
                            AppDesign.radiusPill,
                          ),
                          color: AppDesign.cardSoft,
                          border: Border.all(color: AppDesign.stroke),
                        ),
                        child: Text(
                          preset,
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              KitTextField(controller: _reason, hint: 'Why is stock changing?'),
              const SizedBox(height: 14),
              const KitLabel('Notes'),
              KitTextField(controller: _notes, hint: 'Optional'),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style: TextStyle(color: AppDesign.danger, fontSize: 13),
                ),
              ],
              const SizedBox(height: 18),
              BusyButton(label: 'Post', big: true, onPressed: _submit),
            ],
          ),
        ),
      ],
    );
  }

  /// Compact strip showing current on-hand and the projected balance after
  /// this adjustment — turns a blind form into a checked one.
  Widget _stockPreview(int? onHand, ({int delta, int after})? preview) {
    final negative = preview != null && preview.after < 0;
    final color = negative
        ? AppDesign.danger
        : preview == null
        ? AppDesign.textLo
        : AppDesign.textHi;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppDesign.cardSoft,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(
          color: negative ? AppDesign.danger : AppDesign.stroke,
        ),
      ),
      child: Row(
        children: [
          Icon(
            CupertinoIcons.chart_bar,
            size: 16,
            color: negative ? AppDesign.danger : AppDesign.textLo,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              preview == null
                  ? (onHand == null
                        ? 'Not stocked at this store'
                        : 'On hand ${_stockText(widget.data, _productId, onHand)}')
                  : 'On hand ${_stockText(widget.data, _productId, onHand ?? 0)} → '
                        '${_stockText(widget.data, _productId, preview.after)}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: color,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _directionChip(bool value, String label, IconData icon) {
    final selected = _increase == value;
    return Pressable(
      onTap: () => setState(() => _increase = value),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppDesign.radiusCard),
          color: selected
              ? AppDesign.accent.withValues(alpha: 0.15)
              : AppDesign.cardSoft,
          border: Border.all(
            color: selected ? AppDesign.accent : AppDesign.stroke,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 16,
              color: selected ? AppDesign.accent : AppDesign.textLo,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color: selected ? AppDesign.accent : AppDesign.textLo,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TransferTab extends StatefulWidget {
  final _OpsData data;
  final bool busy;
  final String Function(String) storeName;
  final String Function(String) productName;
  final int? Function(String, String) onHand;
  final Future<void> Function(
    String from,
    String to,
    String product,
    int qty,
    String reason,
  )
  onSubmit;

  const _TransferTab({
    required this.data,
    required this.busy,
    required this.storeName,
    required this.productName,
    required this.onHand,
    required this.onSubmit,
  });

  @override
  State<_TransferTab> createState() => _TransferTabState();
}

class _TransferTabState extends State<_TransferTab> {
  String? _from;
  String? _to;
  String? _product;
  int? _unitIndex;
  final _qty = TextEditingController();
  final _reason = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _qty.dispose();
    _reason.dispose();
    super.dispose();
  }

  List<InventoryItem> get _stockedAtSource {
    if (_from == null) return const [];
    return widget.data.items
        .where((i) => i.stocks.any((s) => s.storeId == _from))
        .toList();
  }

  Product? get _selectedProduct => _findProduct(widget.data, _product);

  Future<void> _submit() async {
    final entered = MoneyUtils.stringToMilliunits(_qty.text.trim());
    if (_from == null || _to == null) {
      return setState(() => _error = 'Pick both stores.');
    }
    if (_from == _to) {
      return setState(() => _error = 'Source and destination must differ.');
    }
    final product = _selectedProduct;
    if (_product == null || product == null) {
      return setState(() => _error = 'Pick a product.');
    }
    if (entered == null || entered <= 0) {
      return setState(() => _error = 'Enter a quantity greater than zero.');
    }
    final unitIndex = _entryUnitIndex(product, _unitIndex);
    final qty = _stockMilliunitsForEntry(product, entered, unitIndex);
    final available = widget.onHand(_from!, _product!);
    if (available != null && qty > available) {
      return setState(
        () => _error =
            'Only ${_stockText(widget.data, _product, available)} available at source.',
      );
    }
    setState(() => _error = null);
    await widget.onSubmit(_from!, _to!, _product!, qty, _reason.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    final available = _from == null || _product == null
        ? null
        : widget.onHand(_from!, _product!);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      children: [
        KitCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const KitLabel('From store'),
              KitSelect<String>(
                value: _from,
                hint: 'Select source',
                options: [
                  for (final s in widget.data.stores) KitOption(s.id, s.name),
                ],
                onChanged: (v) => setState(() {
                  _from = v;
                  _product = null;
                  _unitIndex = null;
                  // A destination equal to the new source is no longer
                  // selectable.
                  if (_to == v) _to = null;
                }),
              ),
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerRight,
                child: Pressable(
                  onTap:
                      _from != null &&
                          _to != null &&
                          widget.data.stores.length > 1
                      ? () => setState(() {
                          final tmp = _from;
                          _from = _to;
                          _to = tmp;
                          _product = null;
                          _unitIndex = null;
                        })
                      : null,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.swap_horiz,
                          size: 14,
                          color: AppDesign.textLo,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          'Swap',
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 2),
              const KitLabel('To store'),
              KitSelect<String>(
                value: _to,
                hint: 'Select destination',
                options: [
                  // The destination can never equal the source.
                  for (final s in widget.data.stores)
                    if (s.id != _from) KitOption(s.id, s.name),
                ],
                onChanged: (v) => setState(() => _to = v),
              ),
              const SizedBox(height: 14),
              const KitLabel('Product'),
              KitSelect<String>(
                value: _product,
                hint: _from == null ? 'Select source first' : 'Select product',
                options: [
                  for (final i in _stockedAtSource)
                    KitOption(
                      i.product.id,
                      i.product.name,
                      sub:
                          'On hand ${_stockText(widget.data, i.product.id, widget.onHand(_from!, i.product.id) ?? 0)}',
                    ),
                ],
                onChanged: _from == null
                    ? null
                    : (v) => setState(() {
                        _product = v;
                        _unitIndex = null;
                      }),
              ),
              if (available != null) ...[
                const SizedBox(height: 10),
                Text(
                  'Available at source: '
                  '${_stockText(widget.data, _product, available)}',
                  style: TextStyle(color: AppDesign.textLo, fontSize: 13),
                ),
              ],
              const SizedBox(height: 14),
              KitLabel(
                'Quantity${_entryUnitSuffix(_selectedProduct, _entryUnitIndex(_selectedProduct, _unitIndex))}',
              ),
              KitTextField(controller: _qty, hint: 'e.g. 2.5', numeric: true),
              _unitPicker(
                product: _selectedProduct,
                unitIndex: _entryUnitIndex(_selectedProduct, _unitIndex),
                onSelected: (v) => setState(() => _unitIndex = v),
              ),
              const SizedBox(height: 14),
              const KitLabel('Reason'),
              KitTextField(controller: _reason, hint: 'Optional'),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style: TextStyle(color: AppDesign.danger, fontSize: 13),
                ),
              ],
              const SizedBox(height: 18),
              BusyButton(label: 'Post', big: true, onPressed: _submit),
            ],
          ),
        ),
      ],
    );
  }
}

class _StocktakeTab extends StatefulWidget {
  final _OpsData data;
  final bool busy;
  final StockOperationsRepository repository;
  final String userId;
  final String Function(String) storeName;
  final String Function(String) productName;
  final int? Function(String, String) onHand;
  final VoidCallback onChanged;

  const _StocktakeTab({
    required this.data,
    required this.busy,
    required this.repository,
    required this.userId,
    required this.storeName,
    required this.productName,
    required this.onHand,
    required this.onChanged,
  });

  @override
  State<_StocktakeTab> createState() => _StocktakeTabState();
}

class _StocktakeTabState extends State<_StocktakeTab> {
  String? _storeId;
  StockOperation? _draft;
  List<StockOperation> _drafts = [];
  final Map<String, TextEditingController> _counts = {};

  /// Per-product entry-unit override; absent means the smallest stock
  /// unit, which keeps the expected-quantity prefill exact.
  final Map<String, int> _countUnitIndex = {};
  int _countUnit(Product product) =>
      _countUnitIndex[product.id] ?? product.unitOptionCount - 1;
  String? _error;

  /// Blind count hides the expected quantity so the operator counts what is
  /// on the shelf, not what the system believes. The system snapshot is
  /// still captured at start, so stale-count detection is unaffected.
  bool _blindCount = false;

  @override
  void dispose() {
    for (final c in _counts.values) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _loadDrafts();
  }

  Future<void> _loadDrafts() async {
    try {
      final ops = await widget.repository.getOperations();
      if (mounted) {
        setState(() {
          _drafts = ops
              .where(
                (o) =>
                    o.kind == StockOperationKind.stocktake &&
                    o.status == StockOperationStatus.draft,
              )
              .toList();
        });
      }
    } catch (_) {}
  }

  /// Products stocked at the selected store, with live on-hand.
  List<InventoryItem> get _stocked {
    if (_storeId == null) return const [];
    return widget.data.items
        .where((i) => i.stocks.any((s) => s.storeId == _storeId))
        .toList();
  }

  void _toggleBlindCount() {
    for (final c in _counts.values) {
      c.dispose();
    }
    setState(() {
      _counts.clear();
      _countUnitIndex.clear();
      _blindCount = !_blindCount;
    });
  }

  void _selectStore(String? id) {
    setState(() {
      _storeId = id;
      _draft = null;
      _counts.clear();
      _countUnitIndex.clear();
      _error = null;
    });
  }

  Future<void> _start() async {
    if (_storeId == null) {
      return setState(() => _error = 'Pick a store first.');
    }
    final counted = <String, int>{};
    for (final entry in _counts.entries) {
      final qty = MoneyUtils.stringToMilliunits(entry.value.text.trim());
      if (qty == null || qty < 0) {
        return setState(
          () => _error = 'Every count must be a quantity of zero or more.',
        );
      }
      final product = _findProduct(widget.data, entry.key);
      if (product == null) {
        return setState(
          () => _error = 'A counted product is no longer listed.',
        );
      }
      final unitIndex = _countUnit(product);
      counted[entry.key] = _stockMilliunitsForEntry(product, qty, unitIndex);
    }
    if (counted.isEmpty) {
      return setState(() => _error = 'Enter at least one count.');
    }
    setState(() => _error = null);
    try {
      final op = await widget.repository.startStocktake(
        storeId: _storeId!,
        countedMilliunits: counted,
        userId: widget.userId,
      );
      // A draft moves no stock, so no parent refresh — reloading here would
      // unmount this tab and drop the review the operator is about to confirm.
      await _loadDrafts();
      if (mounted) {
        setState(() {
          _draft = op;
          _counts.clear();
        });
        await showResult(context, ok: true, title: 'Stocktake started');
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = friendlyError(e));
      }
    }
  }

  Future<void> _confirm(StockOperation op) async {
    try {
      await widget.repository.confirmStocktake(
        operationId: op.id,
        userId: widget.userId,
      );
      widget.onChanged();
      await _loadDrafts();
      if (mounted) {
        setState(() => _draft = null);
        await showResult(context, ok: true, title: 'Stocktake posted');
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = friendlyError(e));
      }
    }
  }

  Future<void> _cancel(StockOperation op) async {
    try {
      await widget.repository.cancelStocktake(
        operationId: op.id,
        userId: widget.userId,
      );
      widget.onChanged();
      await _loadDrafts();
      if (mounted && _draft?.id == op.id) setState(() => _draft = null);
    } catch (e) {
      if (mounted) setState(() => _error = friendlyError(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final draft = _draft;
    if (draft != null) return _draftReview(draft);
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
      children: [
        if (_drafts.isNotEmpty) ...[
          _FieldLabel('Open stocktakes'),
          for (final d in _drafts) _draftRow(d),
          const SizedBox(height: 16),
        ],
        _FieldLabel('Store'),
        AppDropdownField<String>(
          value: _storeId,
          hint: 'Select store to count',
          searchable: true,
          searchHint: 'Search stores…',
          options: [
            for (final s in widget.data.stores)
              AnchoredOption(value: s.id, title: s.name),
          ],
          onChanged: _selectStore,
        ),
        if (_storeId != null) ...[
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(child: _FieldLabel('Counted quantities')),
              Pressable(
                onTap: _toggleBlindCount,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(AppDesign.radiusPill),
                    color: _blindCount
                        ? AppDesign.accent.withValues(alpha: 0.15)
                        : AppDesign.cardSoft,
                    border: Border.all(
                      color: _blindCount ? AppDesign.accent : AppDesign.stroke,
                    ),
                  ),
                  child: Text(
                    _blindCount ? 'Blind count on' : 'Blind count',
                    style: TextStyle(
                      color: _blindCount ? AppDesign.accent : AppDesign.textLo,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (_storeId != null && _blindCount)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text(
                'Expected quantities are hidden — enter what you count.',
                style: TextStyle(color: AppDesign.textLo, fontSize: 12),
              ),
            ),
          if (_stocked.isEmpty)
            Text(
              'No products are stocked at this store.',
              style: TextStyle(color: AppDesign.textLo, fontSize: 13),
            )
          else
            for (final item in _stocked) _countRow(item),
        ],
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(
            _error!,
            style: TextStyle(color: AppDesign.danger, fontSize: 13),
          ),
        ],
        if (_storeId != null && _stocked.isNotEmpty) ...[
          const SizedBox(height: 18),
          GlowButton(
            label: 'Start stocktake',
            height: 46,
            onPressed: widget.busy ? null : _start,
          ),
        ],
      ],
    );
  }

  Widget _draftRow(StockOperation d) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              'Stocktake · ${widget.storeName(d.storeId)} · ${d.lines.length} lines',
              style: TextStyle(color: AppDesign.textHi, fontSize: 13),
            ),
          ),
          Pressable(
            onTap: () => setState(() => _draft = d),
            child: Text(
              'Review',
              style: TextStyle(
                color: AppDesign.accent,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 14),
          Pressable(
            onTap: () => _cancel(d),
            child: Text(
              'Cancel',
              style: TextStyle(
                color: AppDesign.danger,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _countRow(InventoryItem item) {
    final stock = item.stocks.firstWhere(
      (s) => s.storeId == _storeId,
      orElse: () => item.stocks.first,
    );
    final controller = _counts.putIfAbsent(item.product.id, () {
      final c = TextEditingController();
      // Prefill with the expected quantity unless blind counting is on —
      // the operator edits only the lines that differ, which keeps
      // counting fast and honest.
      if (!_blindCount) {
        c.text = MoneyUtils.milliunitsToString(stock.onHandMilliunits);
      }
      return c;
    });
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.product.name,
                  style: TextStyle(color: AppDesign.textHi, fontSize: 13),
                ),
                if (!_blindCount)
                  Text(
                    'exp ${item.product.formatStockBreakdown(stock.onHandMilliunits)}',
                    style: TextStyle(color: AppDesign.textLo, fontSize: 12),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          SizedBox(
            width: 116,
            // Typing replaces the expected number instead of joining it.
            child: Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onFocusChange: (focused) {
                if (!focused) return;
                controller.selection = TextSelection(
                  baseOffset: 0,
                  extentOffset: controller.text.length,
                );
              },
              child: TextField(
                controller: controller,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: _inputDecoration('counted'),
              ),
            ),
          ),
          if (item.product.unitOptionCount > 1) ...[
            const SizedBox(width: 6),
            _countUnitPicker(item.product),
          ],
        ],
      ),
    );
  }

  /// Compact per-row unit picker for multi-unit products. Switching units
  /// clears the typed count — a number quoted in one unit must never be
  /// silently reinterpreted as another.
  Widget _countUnitPicker(Product product) {
    final unitIndex = _countUnit(product);
    return Builder(
      builder: (anchorContext) => Pressable(
        onTap: () async {
          final picked = await showAnchoredPanel<int>(
            context: anchorContext,
            panelBuilder: (panelContext, close) => AnchoredOptionsPanel<int>(
              options: [
                for (var i = 0; i < product.unitOptionCount; i++)
                  AnchoredOption(
                    value: i,
                    title: product.unitLabelAt(i),
                    selected: i == unitIndex,
                  ),
              ],
              close: close,
            ),
          );
          if (picked != null) {
            setState(() {
              _countUnitIndex[product.id] = picked;
              _counts[product.id]?.clear();
            });
          }
        },
        child: Container(
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: AppDesign.cardSoft,
            borderRadius: BorderRadius.circular(AppDesign.radiusCard),
            border: Border.all(color: AppDesign.stroke),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                product.unitLabelAt(unitIndex),
                style: TextStyle(color: AppDesign.textHi, fontSize: 12),
              ),
              Icon(
                CupertinoIcons.chevron_down,
                size: 12,
                color: AppDesign.textLo,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _draftReview(StockOperation draft) {
    final lines = draft.lines;
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
      children: [
        Text(
          'Review stocktake',
          style: TextStyle(
            color: AppDesign.textHi,
            fontSize: 16,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '${widget.storeName(draft.storeId)} · ${lines.length} lines',
          style: TextStyle(color: AppDesign.textLo, fontSize: 13),
        ),
        const SizedBox(height: 14),
        for (final line in lines) _varianceRow(line),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(
            _error!,
            style: TextStyle(color: AppDesign.danger, fontSize: 13),
          ),
        ],
        const SizedBox(height: 18),
        GlowButton(
          label: 'Confirm stocktake',
          height: 46,
          onPressed: widget.busy ? null : () => _confirm(draft),
        ),
        const SizedBox(height: 10),
        Pressable(
          onTap: widget.busy ? null : () => _cancel(draft),
          child: Center(
            child: Text(
              'Cancel draft',
              style: TextStyle(color: AppDesign.danger, fontSize: 13),
            ),
          ),
        ),
      ],
    );
  }

  Widget _varianceRow(StockOperationLine line) {
    final delta = line.countedMilliunits - line.systemMilliunits;
    final color = delta == 0
        ? AppDesign.textLo
        : delta > 0
        ? AppDesign.success
        : AppDesign.danger;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              widget.productName(line.productId),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppDesign.textHi, fontSize: 13),
            ),
          ),
          Flexible(
            child: Text(
              '${_stockText(widget.data, line.productId, line.systemMilliunits)} → '
              '${_stockText(widget.data, line.productId, line.countedMilliunits)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppDesign.textLo, fontSize: 12),
            ),
          ),
          const SizedBox(width: 10),
          Text(
            delta == 0
                ? '±0'
                : '${delta > 0 ? '+' : ''}${MoneyUtils.milliunitsToString(delta)}',
            style: TextStyle(
              color: color,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _HistoryTab extends StatefulWidget {
  final _OpsData data;
  final StockOperationsRepository repository;
  final String Function(String) storeName;
  final String Function(String) productName;
  final String userId;
  final VoidCallback onChanged;

  const _HistoryTab({
    super.key,
    required this.data,
    required this.repository,
    required this.storeName,
    required this.productName,
    required this.userId,
    required this.onChanged,
  });

  @override
  State<_HistoryTab> createState() => _HistoryTabState();
}

class _HistoryTabState extends State<_HistoryTab> {
  late Future<_HistoryData> _future;
  String? _storeFilter;
  String? _productFilter;
  String? _kindFilter;
  DateTime? _from;
  DateTime? _to;
  static const _pageSize = 200;
  final List<StockMovementEntry> _movements = [];
  bool _hasMore = false;
  bool _loadingMore = false;

  static const _kinds = [
    'SALE_DEDUCTION',
    'VOID_RESTORATION',
    'ADJUSTMENT_IN',
    'ADJUSTMENT_OUT',
    'TRANSFER_OUT',
    'TRANSFER_IN',
    'STOCKTAKE_IN',
    'STOCKTAKE_OUT',
    'PURCHASE_RECEIPT',
    'SALE_RETURN',
  ];

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<_HistoryData> _load() async {
    final results = await Future.wait([
      widget.repository.getOperations(),
      widget.repository.getMovements(
        storeId: _storeFilter,
        productId: _productFilter,
        kind: _kindFilter,
        from: _from,
        to: _to,
        limit: _pageSize,
      ),
    ]);
    final page = results[1] as List<StockMovementEntry>;
    _movements
      ..clear()
      ..addAll(page);
    _hasMore = page.length == _pageSize;
    return _HistoryData(
      operations: results[0] as List<StockOperation>,
      movements: List.of(_movements),
    );
  }

  /// Appends the next page of the filtered ledger. The repository applies
  /// the same filters, so paging can never skip or duplicate rows.
  Future<void> _loadMore() async {
    if (_loadingMore || !_hasMore) return;
    setState(() => _loadingMore = true);
    try {
      final page = await widget.repository.getMovements(
        storeId: _storeFilter,
        productId: _productFilter,
        kind: _kindFilter,
        from: _from,
        to: _to,
        offset: _movements.length,
        limit: _pageSize,
      );
      if (!mounted) return;
      setState(() {
        _movements.addAll(page);
        _hasMore = page.length == _pageSize;
        _loadingMore = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _loadingMore = false);
        await showResult(
          context,
          ok: false,
          title: 'Something went wrong',
          detail: friendlyError(e),
        );
      }
    }
  }

  Future<void> _reload() async {
    if (!mounted) return;
    _movements.clear();
    _hasMore = false;
    final f = _load();
    setState(() {
      _future = f;
    });
    // A failure is shown in the page.
    await f.then<void>((_) {}, onError: (_) {});
  }

  String _kindLabel(String kind) => switch (kind) {
    'SALE_DEDUCTION' => 'Sale',
    'VOID_RESTORATION' => 'Void restore',
    'ADJUSTMENT_IN' => 'Adjustment +',
    'ADJUSTMENT_OUT' => 'Adjustment −',
    'TRANSFER_OUT' => 'Transfer out',
    'TRANSFER_IN' => 'Transfer in',
    'STOCKTAKE_IN' => 'Stocktake +',
    'STOCKTAKE_OUT' => 'Stocktake −',
    'PURCHASE_RECEIPT' => 'Purchase',
    'SALE_RETURN' => 'Sale return',
    _ => kind,
  };

  int _signedDelta(StockMovementEntry m) => switch (m.kind) {
    'SALE_DEDUCTION' ||
    'ADJUSTMENT_OUT' ||
    'TRANSFER_OUT' ||
    'STOCKTAKE_OUT' => -m.quantityMilliunits,
    _ => m.quantityMilliunits,
  };

  Future<void> _cancelDraft(StockOperation op) async {
    try {
      await widget.repository.cancelStocktake(
        operationId: op.id,
        userId: widget.userId,
      );
      widget.onChanged();
      _reload();
    } catch (e) {
      if (mounted) {
        await showResult(
          context,
          ok: false,
          title: 'Something went wrong',
          detail: friendlyError(e),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        SizedBox(
          height: 44,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 20),
            children: [
              _filterDropdown<String?>(
                hint: 'Type',
                value: _kindFilter,
                options: [
                  const AnchoredOption(value: null, title: 'All types'),
                  for (final k in _kinds)
                    AnchoredOption(value: k, title: _kindLabel(k)),
                ],
                onChanged: (v) {
                  _kindFilter = v;
                  _reload();
                },
              ),
              const SizedBox(width: 8),
              _filterDropdown<String>(
                hint: 'Store',
                value: _storeFilter ?? '',
                options: [
                  const AnchoredOption(value: '', title: 'All stores'),
                  for (final s in widget.data.stores)
                    AnchoredOption(value: s.id, title: s.name),
                ],
                onChanged: (v) {
                  _storeFilter = v.isEmpty ? null : v;
                  _reload();
                },
              ),
              const SizedBox(width: 8),
              _filterDropdown<String>(
                hint: 'Product',
                value: _productFilter ?? '',
                searchable: true,
                options: [
                  const AnchoredOption(value: '', title: 'All products'),
                  for (final i in widget.data.items)
                    AnchoredOption(value: i.product.id, title: i.product.name),
                ],
                onChanged: (v) {
                  _productFilter = v.isEmpty ? null : v;
                  _reload();
                },
              ),
              const SizedBox(width: 8),
              _dateChip('From', _from, (d) {
                _from = d;
                _reload();
              }),
              const SizedBox(width: 8),
              _dateChip('To', _to, (d) {
                _to = d;
                _reload();
              }),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: FutureBuilder<_HistoryData>(
            future: _future,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(child: CupertinoActivityIndicator());
              }
              if (snapshot.hasError) {
                return Center(
                  child: Text(
                    '${snapshot.error}',
                    style: TextStyle(color: AppDesign.danger),
                  ),
                );
              }
              final data = snapshot.data!;
              final drafts = data.operations
                  .where(
                    (o) =>
                        o.kind == StockOperationKind.stocktake &&
                        o.status == StockOperationStatus.draft,
                  )
                  .toList();
              if (data.movements.isEmpty && drafts.isEmpty) {
                return Center(
                  child: Text(
                    'No stock movements yet.',
                    style: TextStyle(color: AppDesign.textLo, fontSize: 13),
                  ),
                );
              }
              return RefreshIndicator(
                onRefresh: () => refreshNow(context, _reload),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
                  children: [
                    for (final d in drafts) _opRow(d),
                    for (final m in data.movements) _movementRow(m),
                    if (_hasMore)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Center(
                          child: Pressable(
                            onTap: _loadingMore ? null : _loadMore,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                color: AppDesign.cardSoft,
                                borderRadius: BorderRadius.circular(
                                  AppDesign.radiusPill,
                                ),
                                border: Border.all(color: AppDesign.stroke),
                              ),
                              child: Text(
                                _loadingMore
                                    ? 'Loading…'
                                    : 'Load older movements '
                                          '(${_movements.length} shown)',
                                style: TextStyle(
                                  color: AppDesign.accent,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        ),
                      )
                    else if (data.movements.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Center(
                          child: Text(
                            'All ${_movements.length} movements shown.',
                            style: TextStyle(
                              color: AppDesign.textLo,
                              fontSize: 11,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _filterDropdown<T>({
    required String hint,
    required T value,
    required List<AnchoredOption<T>> options,
    required ValueChanged<T> onChanged,
    bool searchable = false,
  }) {
    return SizedBox(
      width: 140,
      height: 36,
      child: AppDropdownField<T>(
        value: value,
        hint: hint,
        dense: true,
        searchable: searchable,
        options: options,
        onChanged: (v) {
          if (v is T) onChanged(v);
        },
      ),
    );
  }

  Widget _dateChip(
    String label,
    DateTime? value,
    ValueChanged<DateTime?> onPick,
  ) {
    return Pressable(
      onTap: () async {
        final now = DateTime.now();
        final picked = await showDatePicker(
          context: context,
          initialDate: value ?? now,
          firstDate: DateTime(2020),
          lastDate: now,
        );
        if (picked != null) onPick(picked);
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppDesign.radiusPill),
          color: AppDesign.cardSoft,
          border: Border.all(color: AppDesign.stroke),
        ),
        child: Text(
          value == null
              ? label
              : '$label ${value.day}/${value.month}/${value.year}',
          style: TextStyle(color: AppDesign.textLo, fontSize: 12),
        ),
      ),
    );
  }

  Widget _opRow(StockOperation op) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppDesign.cardSoft,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.warning.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              'Draft stocktake · ${widget.storeName(op.storeId)} · '
              '${op.lines.length} lines',
              style: TextStyle(color: AppDesign.textHi, fontSize: 13),
            ),
          ),
          Pressable(
            onTap: () => _cancelDraft(op),
            child: Text(
              'Cancel',
              style: TextStyle(
                color: AppDesign.danger,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _movementRow(StockMovementEntry m) {
    final delta = _signedDelta(m);
    final color = delta < 0
        ? AppDesign.danger
        : delta > 0
        ? AppDesign.success
        : AppDesign.textLo;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  widget.productName(m.productId),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: AppDesign.textHi,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                delta == 0
                    ? '±0'
                    : '${delta > 0 ? '+' : ''}${_stockText(widget.data, m.productId, delta)}',
                style: TextStyle(
                  color: color,
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            [
              m.sourceKind?.startsWith('BULK_ORDER_') ?? false
                  ? 'Faktur'
                  : _kindLabel(m.kind),
              widget.storeName(m.storeId),
              ?m.partnerName ?? (m.saleId == null ? null : 'Berari'),
              formatAddisDateTime(m.occurredAt),
              ?m.createdByName,
            ].join(' · '),
            style: TextStyle(color: AppDesign.textLo, fontSize: 12),
          ),
        ],
      ),
    );
  }
}

class _HistoryData {
  final List<StockOperation> operations;
  final List<StockMovementEntry> movements;
  const _HistoryData({required this.operations, required this.movements});
}
