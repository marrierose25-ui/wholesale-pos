import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import '../../core/utils/date_formatter.dart';
import 'purchasing_common.dart';
import 'direct_purchase_flow.dart';
import 'purchase_order_screens.dart';
import 'receipt_detail_screen.dart';

enum _PurchasingTab { suppliers, orders, receipts }

/// Purchasing hub: suppliers, purchase orders and goods receipts. Every
/// write goes through the procurement repositories — the UI never touches
/// stock, the outbox or audit directly. The shell only constructs this
/// screen when the backend exposes all three repositories.
class PurchasingScreen extends StatefulWidget {
  final SupplierRepository supplierRepository;
  final PurchaseOrderRepository purchaseOrderRepository;
  final PurchaseReceiptRepository purchaseReceiptRepository;
  final InventoryRepository inventoryRepository;
  final ProductRepository productRepository;
  final User currentUser;

  /// Direct Purchase write boundary. Independent of the supplier/order/
  /// receipt repositories — when absent the Direct purchase entry point is
  /// simply hidden and the rest of the hub is unaffected.
  final DirectPurchaseRepository? directPurchaseRepository;

  /// Fired after a successful write so the shell can nudge sync + refresh
  /// the inventory tab.
  final VoidCallback? onDataChanged;

  const PurchasingScreen({
    super.key,
    required this.supplierRepository,
    required this.purchaseOrderRepository,
    required this.purchaseReceiptRepository,
    required this.inventoryRepository,
    required this.productRepository,
    required this.currentUser,
    this.directPurchaseRepository,
    this.onDataChanged,
  });

  @override
  State<PurchasingScreen> createState() => _PurchasingScreenState();
}

class _PurchasingScreenState extends State<PurchasingScreen> {
  _PurchasingTab _tab = _PurchasingTab.orders;
  late Future<PurchasingData> _future;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<PurchasingData> _load() async {
    final results = await Future.wait([
      widget.supplierRepository.getSuppliers(),
      widget.purchaseOrderRepository.getOrders(),
      widget.purchaseReceiptRepository.getReceipts(),
      widget.inventoryRepository.getStores(),
      widget.productRepository.getAllActive(),
    ]);
    return PurchasingData(
      suppliers: results[0] as List<Supplier>,
      orders: results[1] as List<PurchaseOrder>,
      receipts: results[2] as List<PurchaseReceipt>,
      stores: results[3] as List<Store>,
      products: results[4] as List<Product>,
    );
  }

  void _refresh() {
    final future = _load();
    setState(() {
      _future = future;
    });
  }

  void _afterMutation() {
    widget.onDataChanged?.call();
    _refresh();
  }

  Future<void> _run(Future<void> Function() action, String success) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      _afterMutation();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(success)),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$e')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Opens the Direct Purchase flow with the catalogue products and stores
  /// already loaded by this screen — the flow never queries a repository
  /// for its inputs. A completed purchase refreshes the hub and inventory.
  Future<void> _openDirectPurchase() async {
    final repository = widget.directPurchaseRepository;
    if (repository == null) return;
    try {
      final data = await _future;
      if (!mounted) return;
      final posted = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => DirectPurchaseFlow(
            products: data.products,
            stores: data.stores,
            repository: repository,
            userId: widget.currentUser.id,
          ),
        ),
      );
      // Refresh whenever the flow closes after a mutation attempt; the
      // success notice is shown ONLY when the flow reports a posted
      // purchase — backing out must never claim one was recorded.
      _afterMutation();
      if (posted == true && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Purchase recorded.')),
        );
      }
    } catch (_) {
      // A failed catalogue load leaves the hub usable; the button simply does
      // nothing rather than surfacing a second error path.
    }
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
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Purchasing',
                          style: TextStyle(
                            color: AppDesign.textHi,
                            fontSize: 22,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.4,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Suppliers, orders and receiving',
                          style: TextStyle(color: AppDesign.textLo, fontSize: 13),
                        ),
                      ],
                    ),
                  ),
                  if (widget.directPurchaseRepository != null)
                    Pressable(
                      onTap: _openDirectPurchase,
                    child: Container(
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: AppDesign.accent),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            CupertinoIcons.bag,
                            size: 14,
                            color: AppDesign.accent,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            'Direct purchase',
                            style: TextStyle(
                              color: AppDesign.accent,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                children: [
                  for (final (tab, label) in const [
                    (_PurchasingTab.suppliers, 'Suppliers'),
                    (_PurchasingTab.orders, 'Orders'),
                    (_PurchasingTab.receipts, 'Receipts'),
                  ]) ...[
                    PurchasingFilterChip(
                      selected: _tab == tab,
                      label: label,
                      onTap: () => setState(() => _tab = tab),
                    ),
                    const SizedBox(width: 8),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: FutureBuilder<PurchasingData>(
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
                  return switch (_tab) {
                    _PurchasingTab.suppliers => SuppliersTab(
                        data: data,
                        repository: widget.supplierRepository,
                        userId: widget.currentUser.id,
                        busy: _busy,
                        onChanged: _afterMutation,
                        run: _run,
                      ),
                    _PurchasingTab.orders => OrdersTab(
                        data: data,
                        orderRepository: widget.purchaseOrderRepository,
                        receiptRepository: widget.purchaseReceiptRepository,
                        userId: widget.currentUser.id,
                        onChanged: _afterMutation,
                      ),
                    _PurchasingTab.receipts => ReceiptsTab(
                        data: data,
                        receiptRepository: widget.purchaseReceiptRepository,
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

// ---------------------------------------------------------------------------
// Suppliers tab
// ---------------------------------------------------------------------------

enum _SupplierFilter { active, archived, all }

class SuppliersTab extends StatefulWidget {
  final PurchasingData data;
  final SupplierRepository repository;
  final String userId;
  final bool busy;
  final VoidCallback onChanged;
  final Future<void> Function(Future<void> Function(), String) run;

  const SuppliersTab({
    super.key,
    required this.data,
    required this.repository,
    required this.userId,
    required this.busy,
    required this.onChanged,
    required this.run,
  });

  @override
  State<SuppliersTab> createState() => _SuppliersTabState();
}

class _SuppliersTabState extends State<SuppliersTab> {
  final _search = TextEditingController();
  _SupplierFilter _filter = _SupplierFilter.active;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<Supplier> get _visible {
    final q = _search.text.trim().toLowerCase();
    return widget.data.suppliers.where((s) {
      if (_filter == _SupplierFilter.active && s.isArchived) return false;
      if (_filter == _SupplierFilter.archived && !s.isArchived) return false;
      if (q.isEmpty) return true;
      return s.name.toLowerCase().contains(q) ||
          (s.phone ?? '').toLowerCase().contains(q) ||
          (s.email ?? '').toLowerCase().contains(q) ||
          (s.contactPerson ?? '').toLowerCase().contains(q);
    }).toList();
  }

  Future<void> _openForm({Supplier? existing}) async {
    final changed = await showDialog<bool>(
      context: context,
      builder: (_) => _SupplierFormDialog(
        repository: widget.repository,
        userId: widget.userId,
        existing: existing,
      ),
    );
    if (changed == true) widget.onChanged();
  }

  Future<void> _openDetail(Supplier supplier) async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppDesign.card,
        title: Text(
          supplier.name,
          style: TextStyle(color: AppDesign.textHi),
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (supplier.isArchived)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    'Archived — hidden from new orders',
                    style: TextStyle(color: AppDesign.warning, fontSize: 12),
                  ),
                ),
              _detailRow('Contact', supplier.contactPerson),
              _detailRow('Phone', supplier.phone),
              _detailRow('Email', supplier.email),
              _detailRow('Address', supplier.address),
              _detailRow('Notes', supplier.notes),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text('Close', style: TextStyle(color: AppDesign.textLo)),
          ),
          if (!supplier.isArchived)
            TextButton(
              onPressed: () {
                Navigator.of(dialogContext).pop();
                _confirmArchive(supplier);
              },
              child: Text('Archive', style: TextStyle(color: AppDesign.danger)),
            )
          else
            TextButton(
              onPressed: () async {
                Navigator.of(dialogContext).pop();
                await widget.run(
                  () => widget.repository.unarchiveSupplier(
                    id: supplier.id,
                    userId: widget.userId,
                  ),
                  'Supplier restored.',
                );
              },
              child: Text('Restore', style: TextStyle(color: AppDesign.accent)),
            ),
          if (!supplier.isArchived)
            FilledButton(
              onPressed: () {
                Navigator.of(dialogContext).pop();
                _openForm(existing: supplier);
              },
              child: const Text('Edit'),
            ),
        ],
      ),
    );
  }

  Widget _detailRow(String label, String? value) {
    if (value == null || value.trim().isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(color: AppDesign.textLo, fontSize: 11),
          ),
          Text(
            value,
            style: TextStyle(color: AppDesign.textHi, fontSize: 13),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmArchive(Supplier supplier) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppDesign.card,
        title: Text(
          'Archive ${supplier.name}?',
          style: TextStyle(color: AppDesign.textHi),
        ),
        content: Text(
          'Archived suppliers disappear from new purchase orders. '
          'Existing orders and receipts keep their history.',
          style: TextStyle(color: AppDesign.textLo, fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text('Keep', style: TextStyle(color: AppDesign.textLo)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppDesign.danger),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Archive'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await widget.run(
      () => widget.repository.archiveSupplier(
        id: supplier.id,
        userId: widget.userId,
      ),
      'Supplier archived.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final visible = _visible;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _search,
                  onChanged: (_) => setState(() {}),
                  decoration: purchasingInputDecoration('Search suppliers'),
                ),
              ),
              const SizedBox(width: 10),
              GlowButton(
                label: 'Add',
                height: 46,
                expanded: false,
                onPressed: widget.busy ? null : () => _openForm(),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(
            children: [
              for (final (filter, label) in const [
                (_SupplierFilter.active, 'Active'),
                (_SupplierFilter.archived, 'Archived'),
                (_SupplierFilter.all, 'All'),
              ]) ...[
                PurchasingFilterChip(
                  selected: _filter == filter,
                  label: label,
                  onTap: () => setState(() => _filter = filter),
                ),
                const SizedBox(width: 8),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        Expanded(
          child: visible.isEmpty
              ? PurchasingEmptyState(
                  icon: CupertinoIcons.person_2,
                  title: _search.text.trim().isEmpty
                      ? 'No suppliers yet'
                      : 'No matching suppliers',
                  subtitle: _search.text.trim().isEmpty
                      ? 'Add your first supplier to start ordering stock.'
                      : 'Try a different search.',
                )
              : RefreshIndicator(
                  onRefresh: () async => widget.onChanged(),
                  child: ListView.separated(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
                    itemCount: visible.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, i) {
                      final s = visible[i];
                      final subtitle = [
                        if ((s.contactPerson ?? '').isNotEmpty)
                          s.contactPerson!,
                        if ((s.phone ?? '').isNotEmpty) s.phone!,
                      ].join(' · ');
                      return PurchasingCard(
                        onTap: () => _openDetail(s),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    s.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: AppDesign.textHi,
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  if (subtitle.isNotEmpty) ...[
                                    const SizedBox(height: 3),
                                    Text(
                                      subtitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: AppDesign.textLo,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            if (s.isArchived)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: AppDesign.cardSoft,
                                  borderRadius: BorderRadius.circular(
                                    AppDesign.radiusPill,
                                  ),
                                ),
                                child: Text(
                                  'Archived',
                                  style: TextStyle(
                                    color: AppDesign.textLo,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }
}

/// Create/edit supplier form. Keeps the entered values on validation or
/// repository failure — the dialog only closes after a successful write.
class _SupplierFormDialog extends StatefulWidget {
  final SupplierRepository repository;
  final String userId;
  final Supplier? existing;

  const _SupplierFormDialog({
    required this.repository,
    required this.userId,
    this.existing,
  });

  @override
  State<_SupplierFormDialog> createState() => _SupplierFormDialogState();
}

class _SupplierFormDialogState extends State<_SupplierFormDialog> {
  late final TextEditingController _name;
  final _contact = TextEditingController();
  final _phone = TextEditingController();
  final _email = TextEditingController();
  final _address = TextEditingController();
  final _notes = TextEditingController();
  String? _error;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _name = TextEditingController(text: e?.name ?? '');
    _contact.text = e?.contactPerson ?? '';
    _phone.text = e?.phone ?? '';
    _email.text = e?.email ?? '';
    _address.text = e?.address ?? '';
    _notes.text = e?.notes ?? '';
  }

  @override
  void dispose() {
    _name.dispose();
    _contact.dispose();
    _phone.dispose();
    _email.dispose();
    _address.dispose();
    _notes.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_name.text.trim().isEmpty) {
      setState(() => _error = 'Supplier name is required.');
      return;
    }
    setState(() {
      _error = null;
      _saving = true;
    });
    String? blank(String v) => v.trim().isEmpty ? null : v.trim();
    try {
      final existing = widget.existing;
      if (existing == null) {
        await widget.repository.createSupplier(
          name: _name.text,
          contactPerson: blank(_contact.text),
          phone: blank(_phone.text),
          email: blank(_email.text),
          address: blank(_address.text),
          notes: blank(_notes.text),
          userId: widget.userId,
        );
      } else {
        await widget.repository.updateSupplier(
          id: existing.id,
          name: _name.text,
          contactPerson: blank(_contact.text),
          phone: blank(_phone.text),
          email: blank(_email.text),
          address: blank(_address.text),
          notes: blank(_notes.text),
          userId: widget.userId,
        );
      }
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _saving = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.existing != null;
    return AlertDialog(
      backgroundColor: AppDesign.card,
      title: Text(
        editing ? 'Edit supplier' : 'New supplier',
        style: TextStyle(color: AppDesign.textHi),
      ),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: _name,
                decoration: purchasingInputDecoration('Name *'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _contact,
                decoration: purchasingInputDecoration('Contact person'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _phone,
                decoration: purchasingInputDecoration('Phone'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _email,
                decoration: purchasingInputDecoration('Email'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _address,
                decoration: purchasingInputDecoration('Address'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _notes,
                maxLines: 2,
                decoration: purchasingInputDecoration('Notes'),
              ),
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  style: TextStyle(color: AppDesign.danger, fontSize: 13),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: Text('Cancel', style: TextStyle(color: AppDesign.textLo)),
        ),
        GlowButton(
          label: editing ? 'Save changes' : 'Create supplier',
          height: 40,
          expanded: false,
          onPressed: _saving ? null : _save,
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Receipts tab
// ---------------------------------------------------------------------------

class ReceiptsTab extends StatelessWidget {
  final PurchasingData data;
  final PurchaseReceiptRepository receiptRepository;

  const ReceiptsTab({
    super.key,
    required this.data,
    required this.receiptRepository,
  });

  @override
  Widget build(BuildContext context) {
    final receipts = data.receipts;
    if (receipts.isEmpty) {
      return const PurchasingEmptyState(
        icon: CupertinoIcons.cube_box,
        title: 'No receipts yet',
        subtitle: 'Posted goods receipts appear here once orders start arriving.',
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
      itemCount: receipts.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, i) {
        final r = receipts[i];
        final order = orderById(data, r.orderId);
        return PurchasingCard(
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => PurchaseReceiptDetailScreen(
                repository: receiptRepository,
                receipt: r,
                data: data,
              ),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      order == null
                          ? 'Receipt'
                          : orderTitle(data, order),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${storeName(data, r.storeId)} · '
                      '${formatAddisDateTime(r.receivedAt)} · '
                      '${r.lines.length} line${r.lines.length == 1 ? '' : 's'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: AppDesign.textLo, fontSize: 12),
                    ),
                  ],
                ),
              ),
              Icon(
                CupertinoIcons.chevron_right,
                size: 16,
                color: AppDesign.textLo,
              ),
            ],
          ),
        );
      },
    );
  }
}
