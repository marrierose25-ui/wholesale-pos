import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';

/// Store management: the locations that hold inventory stock. Deliberately
/// simple — a name is the only field; a store can only be deleted while it
/// holds no product stock at all.
class StoresScreen extends StatefulWidget {
  final InventoryRepository repository;
  final bool canManagePosDeduction;
  final String currentUserId;

  /// Fired after a local write so the shell can nudge the sync engine.
  final VoidCallback? onDataChanged;

  const StoresScreen({
    super.key,
    required this.repository,
    this.canManagePosDeduction = false,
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

  void refresh() {
    final future = _load();
    setState(() {
      _future = future;
    });
  }

  void _snack(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: isError ? AppDesign.danger : AppDesign.card,
        ),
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
      _snack('$e', isError: true);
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
      _snack('$error', isError: true);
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
      _snack('$error', isError: true);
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
      _snack('$e', isError: true);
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
      final stock = item.stocks.firstWhere(
        (s) => s.storeId == storeId,
        orElse: () => item.stocks.first,
      );
      if (stock.onHandMilliunits != 0) return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 16, 20, 8),
              child: Row(
                children: [
                  IconButton(
                    tooltip: 'Back to Inventory',
                    icon: const Icon(CupertinoIcons.back),
                    color: AppDesign.textHi,
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Stores',
                          style: TextStyle(
                            color: AppDesign.textHi,
                            fontSize: 22,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.4,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Locations that hold your stock',
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Pressable(
                    onTap: _createStore,
                    child: Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: AppDesign.buttonGradient,
                      ),
                      child: const Icon(
                        CupertinoIcons.add,
                        color: AppDesign.onBlue,
                        size: 20,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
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
                          '${snapshot.error}',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: AppDesign.danger),
                        ),
                      ),
                    );
                  }
                  final data = snapshot.data!;
                  _lastStores = data.stores;
                  final stores = data.stores;
                  if (stores.isEmpty) {
                    return Center(
                      child: Padding(
                        padding: const EdgeInsets.all(32),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconChip(icon: CupertinoIcons.bag, size: 56),
                            const SizedBox(height: 12),
                            Text(
                              'No stores yet',
                              style: TextStyle(
                                color: AppDesign.textHi,
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              'Add a store to start tracking stock by location.',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: AppDesign.textLo,
                                fontSize: 13,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }
                  return ListView.separated(
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
                    itemCount: stores.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, i) {
                      final store = stores[i];
                      final stocked = _stockedProductCount(data, store.id);
                      final hasNonZero = _hasNonZeroStock(data, store.id);
                      final deletable = !hasNonZero;
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 14,
                        ),
                        decoration: BoxDecoration(
                          color: AppDesign.card,
                          borderRadius: BorderRadius.circular(
                            AppDesign.radiusCard,
                          ),
                          border: Border.all(color: AppDesign.stroke),
                          boxShadow: AppDesign.cardShadow(),
                        ),
                        child: Row(
                          children: [
                            IconChip(icon: CupertinoIcons.bag, size: 40),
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
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    [
                                      stocked == 0
                                          ? 'Empty'
                                          : '$stocked '
                                                'product${stocked == 1 ? '' : 's'} stocked',
                                      store.posDirectDeduction
                                          ? 'POS deducts stock'
                                          : 'No automatic POS deduction',
                                      store.autoPicklist
                                          ? 'Auto picklist'
                                          : '',
                                    ].where((s) => s.isNotEmpty).join(' · '),
                                    style: TextStyle(
                                      color: AppDesign.textLo,
                                      fontSize: 11,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (widget.canManagePosDeduction)
                              Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        'POS deduct',
                                        style: TextStyle(
                                          color: AppDesign.textLo,
                                          fontSize: 11,
                                        ),
                                      ),
                                      Switch(
                                        value: store.posDirectDeduction,
                                        onChanged: (value) =>
                                            _setPosDeduction(store, value),
                                        activeThumbColor: AppDesign.accent,
                                      ),
                                    ],
                                  ),
                                  if (store.posDirectDeduction) ...[
                                    const SizedBox(height: 4),
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          'Auto picklist',
                                          style: TextStyle(
                                            color: AppDesign.textLo,
                                            fontSize: 11,
                                          ),
                                        ),
                                        Switch(
                                          value: store.autoPicklist,
                                          onChanged: (value) =>
                                              _setAutoPicklist(store, value),
                                          activeThumbColor: AppDesign.accent,
                                        ),
                                      ],
                                    ),
                                  ],
                                ],
                              ),
                            Tooltip(
                              message: deletable
                                  ? 'Delete store'
                                  : 'Remove all stock before deleting (zero is okay)',
                              child: Pressable(
                                onTap: deletable
                                    ? () => _deleteStore(store)
                                    : null,
                                child: Padding(
                                  padding: const EdgeInsets.all(8),
                                  child: Icon(
                                    CupertinoIcons.trash,
                                    size: 18,
                                    color: deletable
                                        ? AppDesign.danger
                                        : AppDesign.textFaint,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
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
  const _NewStoreDialog({required this.existingNames});

  @override
  State<_NewStoreDialog> createState() => _NewStoreDialogState();
}

class _NewStoreDialogState extends State<_NewStoreDialog> {
  final TextEditingController _controller = TextEditingController();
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
      backgroundColor: AppDesign.card,
      title: Text('New store', style: TextStyle(color: AppDesign.textHi)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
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
