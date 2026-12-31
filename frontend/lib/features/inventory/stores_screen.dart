import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../core/shell/refresh.dart';
import '../../core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// Store management: the locations that hold inventory stock. Deliberately
/// simple — a name is the only field; a store can only be deleted while it
/// holds no product stock at all.
class StoresScreen extends StatefulWidget {
  final InventoryRepository repository;
  final bool canManagePosDeduction;
  final bool canEditStores;
  final String currentUserId;

  /// Fired after a local write so the shell can nudge the sync engine.
  final VoidCallback? onDataChanged;

  const StoresScreen({
    super.key,
    required this.repository,
    this.canManagePosDeduction = false,
    this.canEditStores = true,
    this.currentUserId = '',
    this.onDataChanged,
  });

  @override
  State<StoresScreen> createState() => StoresScreenState();
}

class StoresScreenState extends State<StoresScreen> {
  late Future<_StoresData> _future;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<_StoresData> _load() async {
    final results = await Future.wait([
      widget.repository.getStores(),
      widget.repository.getInventory(),
    ]);
    return _StoresData(
      stores: results[0] as List<Store>,
      items: results[1] as List<InventoryItem>,
    );
  }

  Future<void> refresh() async {
    if (!mounted) return;
    final future = _load();
    setState(() {
      _future = future;
    });
    // A failure is shown in the page.
    await future.then<void>((_) {}, onError: (_) {});
  }

  void _snack(String message, {bool isError = false}) {
    if (!mounted) return;
    showResult(
      context,
      ok: !isError,
      title: isError ? 'Not saved' : message,
      detail: isError ? message : null,
    );
  }

  Future<void> _createStore() async {
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => _NewStoreDialog(
        existingNames: _lastStores.map((s) => s.name).toList(),
      ),
    );
    if (name == null || !mounted) return;
    try {
      await widget.repository.createStore(name);
      widget.onDataChanged?.call();
      refresh();
      _snack('Store created.');
    } catch (e) {
      _snack(friendlyError(e), isError: true);
    }
  }

  /// Last loaded store list — lets the create dialog reject duplicates and
  /// casing collisions before they reach the repository.
  List<Store> _lastStores = const [];

  Future<void> _setAutoPicklist(Store store, bool enabled) async {
    final repository = widget.repository;
    if (repository is! StorePosConfigurationRepository) {
      _snack('Store POS configuration is unavailable.', isError: true);
      return;
    }
    try {
      final configuration = repository as StorePosConfigurationRepository;
      await configuration.setStoreAutoPicklistAsOwner(
        store.id,
        enabled,
        userId: widget.currentUserId,
      );
      widget.onDataChanged?.call();
      refresh();
      _snack(
        enabled
            ? 'Auto picklist enabled for ${store.name}.'
            : 'Auto picklist disabled for ${store.name}.',
      );
    } catch (error) {
      _snack(friendlyError(error), isError: true);
    }
  }

  Future<void> _setPosDeduction(Store store, bool enabled) async {
    final repository = widget.repository;
    if (repository is! StorePosConfigurationRepository) {
      _snack('Store POS configuration is unavailable.', isError: true);
      return;
    }
    try {
      final configuration = repository as StorePosConfigurationRepository;
      await configuration.setStorePosDirectDeductionAsOwner(
        store.id,
        enabled,
        userId: widget.currentUserId,
      );
      widget.onDataChanged?.call();
      refresh();
      _snack(
        enabled
            ? 'POS stock deduction enabled for ${store.name}.'
            : 'POS stock deduction disabled for ${store.name}.',
      );
    } catch (error) {
      _snack(friendlyError(error), isError: true);
    }
  }

  Future<void> _renameStore(Store store) async {
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => _NewStoreDialog(
        title: 'Rename store',
        initialName: store.name,
        existingNames: [
          for (final s in _lastStores)
            if (s.id != store.id) s.name,
        ],
      ),
    );
    if (name == null || !mounted) return;
    try {
      await widget.repository.renameStore(store.id, name);
      widget.onDataChanged?.call();
      refresh();
      _snack('Store renamed.');
    } catch (e) {
      _snack(friendlyError(e), isError: true);
    }
  }

  Future<void> _deleteStore(Store store) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppDesign.card,
        title: Text(
          'Delete ${store.name}?',
          style: TextStyle(color: AppDesign.textHi),
        ),
        content: Text(
          'Only an empty store can be deleted. This cannot be undone.',
          style: TextStyle(color: AppDesign.textLo),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text('Cancel', style: TextStyle(color: AppDesign.textLo)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text('Delete', style: TextStyle(color: AppDesign.danger)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await widget.repository.deleteStore(store.id);
      widget.onDataChanged?.call();
      refresh();
      _snack('Store deleted.');
    } catch (e) {
      _snack(friendlyError(e), isError: true);
    }
  }

  /// Products with a stock row at [storeId] — drives the per-store stats
  /// line and the delete guard (deletion allowed only when every on-hand is 0).
  int _stockedProductCount(_StoresData data, String storeId) {
    var count = 0;
    for (final item in data.items) {
      if (item.stocks.any((s) => s.storeId == storeId)) count++;
    }
    return count;
  }

  /// True when every product's on-hand at [storeId] is zero — the
  /// deletion rule matches the repository's check.
  bool _hasNonZeroStock(_StoresData data, String storeId) {
    for (final item in data.items) {
      if (item.stocks.any(
        (s) => s.storeId == storeId && s.onHandMilliunits != 0,
      )) {
        return true;
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final mainButton = TopBarPill(
      key: const ValueKey('stores_new'),
      icon: CupertinoIcons.add,
      label: 'New store',
      onTap: _createStore,
    );
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppTopBar(
        title: 'Stores',
        backTooltip: 'Back to Inventory',
        actions: [
          if (!isPhone(context) && widget.canEditStores) mainButton,
          RefreshButton(onRefresh: refresh),
        ],
      ),
      bottomNavigationBar: widget.canEditStores
          ? PhoneActionBar.of(context, [mainButton])
          : null,
      body: SafeArea(
        child: FutureBuilder<_StoresData>(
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
            _lastStores = data.stores;
            final stores = data.stores;
            return LayoutBuilder(
              builder: (context, constraints) {
                final width = constraints.maxWidth;
                final pad = width < 600 ? 12.0 : 24.0;
                final columns = width >= 1100
                    ? 3
                    : width >= 700
                    ? 2
                    : 1;
                final cardWidth =
                    (width - pad * 2 - (columns - 1) * 14) / columns;
                return SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(pad, 16, pad, 28),
                  child: Wrap(
                    spacing: 14,
                    runSpacing: width < 600 ? 0 : 14,
                    children: [
                      for (final store in stores)
                        SizedBox(
                          width: cardWidth,
                          child: _storeCard(data, store),
                        ),
                      if (width >= 600)
                        if (widget.canEditStores)
                          SizedBox(width: cardWidth, child: _newStoreCard()),
                    ],
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }

  Widget _storeCard(_StoresData data, Store store) {
    final stocked = _stockedProductCount(data, store.id);
    final deletable = !_hasNonZeroStock(data, store.id);
    final kind = store.autoPicklist ? 'Warehouse' : 'Shop counter';
    final initial = store.name.trim().isEmpty
        ? 'S'
        : store.name.trim().characters.first.toUpperCase();
    return CardBox(
      key: ValueKey('store_card_${store.id}'),
      padding: const EdgeInsets.fromLTRB(16, 14, 8, 14),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
        boxShadow: AppDesign.cardShadow(),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 42,
            height: 42,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: AppDesign.accent.withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: Text(
              initial,
              style: TextStyle(
                color: AppDesign.accent,
                fontSize: 17,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  store.name,
                  style: TextStyle(
                    color: AppDesign.textHi,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  kind,
                  style: TextStyle(color: AppDesign.textLo, fontSize: 12),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    if (store.autoPicklist)
                      const StatusChip(
                        'Auto picklist',
                        tone: StatusTone.blue,
                      ),
                    StatusChip(
                      store.posDirectDeduction
                          ? 'POS deducts stock'
                          : 'No POS deduction',
                      tone: store.posDirectDeduction
                          ? StatusTone.green
                          : StatusTone.grey,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  stocked == 0
                      ? 'Empty'
                      : '$stocked item${stocked == 1 ? '' : 's'}',
                  style: TextStyle(
                    color: AppDesign.textHi,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
          MoreMenu(
            items: [
              if (widget.canEditStores)
                MoreMenuItem(
                  label: 'Rename',
                  onTap: () => _renameStore(store),
                ),
              if (widget.canManagePosDeduction) ...[
                MoreMenuItem(
                  label: store.posDirectDeduction
                      ? 'Turn off POS deduction'
                      : 'Turn on POS deduction',
                  onTap: () =>
                      _setPosDeduction(store, !store.posDirectDeduction),
                ),
                if (store.posDirectDeduction)
                  MoreMenuItem(
                    label: store.autoPicklist
                        ? 'Turn off auto picklist'
                        : 'Turn on auto picklist',
                    onTap: () => _setAutoPicklist(store, !store.autoPicklist),
                  ),
              ],
              if (widget.canEditStores)
                MoreMenuItem(
                  label: deletable
                      ? 'Delete store'
                      : 'Delete store (remove stock first)',
                  danger: true,
                  enabled: deletable,
                  onTap: () => _deleteStore(store),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _newStoreCard() {
    return Pressable(
      key: const ValueKey('stores_new_card'),
      onTap: _createStore,
      child: CustomPaint(
        painter: _DashedBorderPainter(color: AppDesign.stroke),
        child: Container(
          height: 120,
          alignment: Alignment.center,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(CupertinoIcons.add, size: 16, color: AppDesign.accent),
              const SizedBox(width: 8),
              Text(
                'New store',
                style: TextStyle(
                  color: AppDesign.accent,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Dashed rounded outline for the "+ New store" card.
class _DashedBorderPainter extends CustomPainter {
  final Color color;

  const _DashedBorderPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4;
    final rrect = RRect.fromRectAndRadius(
      Offset.zero & size,
      const Radius.circular(14),
    );
    final path = Path()..addRRect(rrect);
    for (final metric in path.computeMetrics()) {
      var d = 0.0;
      while (d < metric.length) {
        canvas.drawPath(metric.extractPath(d, d + 6), paint);
        d += 11;
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorderPainter old) => old.color != color;
}

class _StoresData {
  final List<Store> stores;
  final List<InventoryItem> items;
  const _StoresData({required this.stores, required this.items});
}

/// Owns the store-name controller so it is disposed with the dialog route,
/// not while the field is still tearing down after `showDialog` returns.
/// Validates a non-empty, non-duplicate name before it can be submitted.
class _NewStoreDialog extends StatefulWidget {
  final List<String> existingNames;
  final String title;
  final String? initialName;
  const _NewStoreDialog({
    required this.existingNames,
    this.title = 'New store',
    this.initialName,
  });

  @override
  State<_NewStoreDialog> createState() => _NewStoreDialogState();
}

class _NewStoreDialogState extends State<_NewStoreDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialName ?? '',
  );
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String? _validate(String raw) {
    final name = raw.trim();
    if (name.isEmpty) return 'Enter a store name.';
    final lowered = name.toLowerCase();
    if (widget.existingNames.any((n) => n.trim().toLowerCase() == lowered)) {
      return 'A store with that name already exists.';
    }
    return null;
  }

  void _submit() {
    final error = _validate(_controller.text);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.pop(context, _controller.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      backgroundColor: AppDesign.card,
      title: Text(widget.title, style: TextStyle(color: AppDesign.textHi)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            key: const ValueKey('store_name_field'),
            textCapitalization: TextCapitalization.words,
            style: TextStyle(color: AppDesign.textHi),
            decoration: InputDecoration(
              hintText: 'Store name',
              hintStyle: TextStyle(color: AppDesign.textFaint),
              errorText: _error,
            ),
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text('Cancel', style: TextStyle(color: AppDesign.textLo)),
        ),
        TextButton(
          onPressed: _submit,
          child: Text('Save', style: TextStyle(color: AppDesign.accent)),
        ),
      ],
    );
  }
}
