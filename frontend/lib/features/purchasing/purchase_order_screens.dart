import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import '../../core/utils/date_formatter.dart';
import 'purchasing_common.dart';
import 'receipt_detail_screen.dart';
import 'receiving_screen.dart';

/// Orders tab: every purchase order with a status filter, plus the entry
/// point for creating drafts. Rows open [PurchaseOrderDetailScreen].
class OrdersTab extends StatefulWidget {
  final PurchasingData data;
  final PurchaseOrderRepository orderRepository;
  final PurchaseReceiptRepository receiptRepository;
  final String userId;
  final VoidCallback onChanged;

  const OrdersTab({
    super.key,
    required this.data,
    required this.orderRepository,
    required this.receiptRepository,
    required this.userId,
    required this.onChanged,
  });

  @override
  State<OrdersTab> createState() => _OrdersTabState();
}

class _OrdersTabState extends State<OrdersTab> {
  PurchaseOrderStatus? _statusFilter;

  static const _filters = <(PurchaseOrderStatus?, String)>[
    (null, 'All'),
    (PurchaseOrderStatus.draft, 'Draft'),
    (PurchaseOrderStatus.ordered, 'Ordered'),
    (PurchaseOrderStatus.partiallyReceived, 'Partially received'),
    (PurchaseOrderStatus.fullyReceived, 'Fully received'),
    (PurchaseOrderStatus.cancelled, 'Cancelled'),
  ];

  List<PurchaseOrder> get _visible => widget.data.orders
      .where((o) => _statusFilter == null || o.status == _statusFilter)
      .toList();

  Future<void> _openDetail(String orderId) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PurchaseOrderDetailScreen(
          orderRepository: widget.orderRepository,
          receiptRepository: widget.receiptRepository,
          data: widget.data,
          orderId: orderId,
          userId: widget.userId,
          onChanged: widget.onChanged,
        ),
      ),
    );
    widget.onChanged();
  }

  Future<void> _openCreate() async {
    final created = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => PurchaseOrderFormScreen(
          orderRepository: widget.orderRepository,
          data: widget.data,
          userId: widget.userId,
        ),
      ),
    );
    if (created == true) widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final orders = _visible;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
          child: Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final (status, label) in _filters) ...[
                        PurchasingFilterChip(
                          selected: _statusFilter == status,
                          label: label,
                          onTap: () => setState(() => _statusFilter = status),
                        ),
                        const SizedBox(width: 8),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 10),
              GlowButton(
                label: 'New order',
                height: 46,
                expanded: false,
                onPressed: _openCreate,
              ),
            ],
          ),
        ),
        const SizedBox(height: 2),
        Expanded(
          child: orders.isEmpty
              ? PurchasingEmptyState(
                  icon: CupertinoIcons.doc_text,
                  title: widget.data.orders.isEmpty
                      ? 'No purchase orders yet'
                      : 'No orders with this status',
                  subtitle: widget.data.orders.isEmpty
                      ? 'Create a draft order to start buying stock.'
                      : 'Pick another status filter.',
                )
              : RefreshIndicator(
                  onRefresh: () async => widget.onChanged(),
                  child: ListView.separated(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
                    itemCount: orders.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, i) {
                      final o = orders[i];
                      return PurchasingCard(
                        onTap: () => _openDetail(o.id),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    orderTitle(widget.data, o),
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
                                    '${storeName(widget.data, o.storeId)} · '
                                    '${o.lines.length} line${o.lines.length == 1 ? '' : 's'} · '
                                    '${MoneyUtils.formatBr(o.totalMinorUnits)}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: AppDesign.textLo,
                                      fontSize: 12,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            PurchasingStatusChip(o.status),
                            const SizedBox(width: 4),
                            Icon(
                              CupertinoIcons.chevron_right,
                              size: 16,
                              color: AppDesign.textLo,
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

/// Purchase-order detail: header, lines with ordered/received/outstanding
/// quantities, totals, receipt history and the lifecycle actions allowed
/// for the current status. Reloads itself after every mutation.
class PurchaseOrderDetailScreen extends StatefulWidget {
  final PurchaseOrderRepository orderRepository;
  final PurchaseReceiptRepository receiptRepository;
  final PurchasingData data;
  final String orderId;
  final String userId;
  final VoidCallback? onChanged;

  const PurchaseOrderDetailScreen({
    super.key,
    required this.orderRepository,
    required this.receiptRepository,
    required this.data,
    required this.orderId,
    required this.userId,
    this.onChanged,
  });

  @override
  State<PurchaseOrderDetailScreen> createState() =>
      _PurchaseOrderDetailScreenState();
}

class _PurchaseOrderDetailScreenState
    extends State<PurchaseOrderDetailScreen> {
  late Future<_OrderDetailData> _future;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<_OrderDetailData> _load() async {
    final results = await Future.wait([
      widget.orderRepository.getOrder(widget.orderId),
      widget.receiptRepository.getReceiptsForOrder(widget.orderId),
    ]);
    return _OrderDetailData(
      order: results[0] as PurchaseOrder,
      receipts: results[1] as List<PurchaseReceipt>,
    );
  }

  void _reload() {
    final future = _load();
    setState(() {
      _future = future;
    });
  }

  void _changed() {
    widget.onChanged?.call();
    _reload();
  }

  Future<void> _run(Future<void> Function() action, String success) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      _changed();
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

  Future<void> _confirmSubmit(PurchaseOrder order) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppDesign.card,
        title: Text('Submit order?', style: TextStyle(color: AppDesign.textHi)),
        content: Text(
          'Submitting freezes the lines and unit costs. Stock only moves '
          'when goods are received.',
          style: TextStyle(color: AppDesign.textLo, fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text('Back', style: TextStyle(color: AppDesign.textLo)),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Submit'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _run(
      () => widget.orderRepository
          .submitOrder(id: order.id, userId: widget.userId)
          .then((_) {}),
      'Order submitted.',
    );
  }

  Future<void> _confirmCancel(PurchaseOrder order) async {
    final reason = await showDialog<String?>(
      context: context,
      builder: (dialogContext) => _CancelOrderDialog(),
    );
    if (reason == null) return; // dismissed
    await _run(
      () => widget.orderRepository
          .cancelOrder(
            id: order.id,
            reason: reason.isEmpty ? null : reason,
            userId: widget.userId,
          )
          .then((_) {}),
      'Order cancelled.',
    );
  }

  Future<void> _openEdit(PurchaseOrder order) async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => PurchaseOrderFormScreen(
          orderRepository: widget.orderRepository,
          data: widget.data,
          userId: widget.userId,
          existing: order,
        ),
      ),
    );
    if (saved == true) _changed();
  }

  Future<void> _openReceive(PurchaseOrder order) async {
    final posted = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => ReceivingScreen(
          receiptRepository: widget.receiptRepository,
          order: order,
          data: widget.data,
          userId: widget.userId,
        ),
      ),
    );
    if (posted == true) _changed();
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
                  Pressable(
                    onTap: () => Navigator.of(context).maybePop(),
                    child: Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppDesign.cardSoft,
                        border: Border.all(color: AppDesign.stroke),
                      ),
                      child: Icon(
                        CupertinoIcons.back,
                        size: 18,
                        color: AppDesign.textLo,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Purchase order',
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontSize: 20,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.4,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: FutureBuilder<_OrderDetailData>(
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
                  final detail = snapshot.data!;
                  return _buildDetail(detail.order, detail.receipts);
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDetail(PurchaseOrder order, List<PurchaseReceipt> receipts) {
    final canReceive =
        (order.status == PurchaseOrderStatus.ordered ||
            order.status == PurchaseOrderStatus.partiallyReceived) &&
        order.lines.any((l) => l.outstandingMilliunits > 0);
    final cancellable = order.status != PurchaseOrderStatus.cancelled &&
        order.status != PurchaseOrderStatus.fullyReceived;
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
      children: [
        PurchasingCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      supplierName(widget.data, order.supplierId),
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  PurchasingStatusChip(order.status),
                ],
              ),
              const SizedBox(height: 8),
              _infoRow('Receiving store', storeName(widget.data, order.storeId)),
              _infoRow('Created', formatAddisDateTime(order.createdAt)),
              if (order.submittedAt != null)
                _infoRow('Submitted', formatAddisDateTime(order.submittedAt!)),
              if (order.cancelledAt != null)
                _infoRow('Cancelled', formatAddisDateTime(order.cancelledAt!)),
              if (order.completedAt != null)
                _infoRow('Completed', formatAddisDateTime(order.completedAt!)),
              if ((order.notes ?? '').isNotEmpty)
                _infoRow('Notes', order.notes!),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Text(
          'Lines',
          style: TextStyle(
            color: AppDesign.textLo,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 8),
        for (final line in order.lines) ...[
          PurchasingCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        productName(widget.data, line.productId),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppDesign.textHi,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Text(
                      MoneyUtils.formatBr(line.lineTotalMinorUnits),
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                if ((line.description ?? '').isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    line.description!,
                    style: TextStyle(color: AppDesign.textLo, fontSize: 12),
                  ),
                ],
                const SizedBox(height: 6),
                Text(
                  'Ordered ${MoneyUtils.milliunitsToString(line.orderedMilliunits)} · '
                  'Received ${MoneyUtils.milliunitsToString(line.receivedMilliunits)} · '
                  'Outstanding ${MoneyUtils.milliunitsToString(line.outstandingMilliunits)} '
                  '${productUnit(widget.data, line.productId)} @ '
                  '${MoneyUtils.formatBr(line.unitCostMinorUnits)}',
                  style: TextStyle(color: AppDesign.textLo, fontSize: 12),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],
        PurchasingCard(
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Order total',
                style: TextStyle(
                  color: AppDesign.textLo,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(
                MoneyUtils.formatBr(order.totalMinorUnits),
                style: TextStyle(
                  color: AppDesign.textHi,
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        if (order.isEditable || canReceive || cancellable) ...[
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              if (order.isEditable) ...[
                GlowButton(
                  label: 'Edit draft',
                  height: 44,
                  expanded: false,
                  onPressed: _busy ? null : () => _openEdit(order),
                ),
                GlowButton(
                  label: 'Submit order',
                  height: 44,
                  expanded: false,
                  onPressed: _busy ? null : () => _confirmSubmit(order),
                ),
              ],
              if (canReceive)
                GlowButton(
                  label: 'Receive stock',
                  height: 44,
                  expanded: false,
                  onPressed: _busy ? null : () => _openReceive(order),
                ),
              if (cancellable)
                TextButton(
                  onPressed: _busy ? null : () => _confirmCancel(order),
                  child: Text(
                    'Cancel order',
                    style: TextStyle(color: AppDesign.danger, fontSize: 13),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 18),
        ],
        Text(
          'Receipts (${receipts.length})',
          style: TextStyle(
            color: AppDesign.textLo,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 8),
        if (receipts.isEmpty)
          Text(
            'No receipts posted yet.',
            style: TextStyle(color: AppDesign.textLo, fontSize: 13),
          )
        else
          for (final receipt in receipts) ...[
            PurchasingCard(
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => PurchaseReceiptDetailScreen(
                    repository: widget.receiptRepository,
                    receipt: receipt,
                    data: widget.data,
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
                          '${storeName(widget.data, receipt.storeId)} · '
                          '${formatAddisDateTime(receipt.receivedAt)}',
                          style: TextStyle(
                            color: AppDesign.textHi,
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          '${receipt.lines.length} line${receipt.lines.length == 1 ? '' : 's'}'
                          '${receipt.destinationOverrideReason != null ? ' · override' : ''}',
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 12,
                          ),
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
            ),
            const SizedBox(height: 10),
          ],
      ],
    );
  }

  Widget _infoRow(String label, String value) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 130,
              child: Text(
                label,
                style: TextStyle(color: AppDesign.textLo, fontSize: 12),
              ),
            ),
            Expanded(
              child: Text(
                value,
                style: TextStyle(color: AppDesign.textHi, fontSize: 13),
              ),
            ),
          ],
        ),
      );
}

class _OrderDetailData {
  final PurchaseOrder order;
  final List<PurchaseReceipt> receipts;
  const _OrderDetailData({required this.order, required this.receipts});
}

/// Cancel confirmation with an optional reason, captured into the audit
/// trail through [PurchaseOrderRepository.cancelOrder].
class _CancelOrderDialog extends StatefulWidget {
  @override
  State<_CancelOrderDialog> createState() => _CancelOrderDialogState();
}

class _CancelOrderDialogState extends State<_CancelOrderDialog> {
  final _reason = TextEditingController();

  @override
  void dispose() {
    _reason.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        backgroundColor: AppDesign.card,
        title: Text('Cancel order?', style: TextStyle(color: AppDesign.textHi)),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Posted receipts are kept; only the outstanding quantity is '
                'cancelled.',
                style: TextStyle(color: AppDesign.textLo, fontSize: 13),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _reason,
                decoration: purchasingInputDecoration('Reason (optional)'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text('Back', style: TextStyle(color: AppDesign.textLo)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppDesign.danger),
            onPressed: () => Navigator.of(context).pop(_reason.text.trim()),
            child: const Text('Cancel order'),
          ),
        ],
      );
}

/// Create or edit a DRAFT purchase order. [existing] switches the form to
/// edit mode and prefills every field; only drafts reach this screen.
class PurchaseOrderFormScreen extends StatefulWidget {
  final PurchaseOrderRepository orderRepository;
  final PurchasingData data;
  final String userId;
  final PurchaseOrder? existing;

  const PurchaseOrderFormScreen({
    super.key,
    required this.orderRepository,
    required this.data,
    required this.userId,
    this.existing,
  });

  @override
  State<PurchaseOrderFormScreen> createState() => _PurchaseOrderFormScreenState();
}

class _PoLineDraft {
  String? productId;
  final TextEditingController qty = TextEditingController();
  final TextEditingController cost = TextEditingController();
  final TextEditingController desc = TextEditingController();

  _PoLineDraft({this.productId});

  void dispose() {
    qty.dispose();
    cost.dispose();
    desc.dispose();
  }
}

class _PurchaseOrderFormScreenState extends State<PurchaseOrderFormScreen> {
  String? _supplierId;
  String? _storeId;
  final _notes = TextEditingController();
  final List<_PoLineDraft> _lines = [];
  String? _error;
  bool _saving = false;

  bool get _editing => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _supplierId = existing?.supplierId;
    _storeId = existing?.storeId;
    _notes.text = existing?.notes ?? '';
    if (existing != null) {
      for (final line in existing.lines) {
        _lines.add(
          _PoLineDraft(productId: line.productId)
            ..qty.text = MoneyUtils.milliunitsToString(line.orderedMilliunits)
            ..cost.text = MoneyUtils.minorUnitsToString(line.unitCostMinorUnits)
            ..desc.text = line.description ?? '',
        );
      }
    } else {
      _lines.add(_PoLineDraft());
    }
  }

  @override
  void dispose() {
    _notes.dispose();
    for (final line in _lines) {
      line.dispose();
    }
    super.dispose();
  }

  /// Products offered in the line picker: the active catalogue plus any
  /// product already on the order that has since been deactivated.
  List<Product> get _pickableProducts {
    final products = List<Product>.of(widget.data.products);
    final known = products.map((p) => p.id).toSet();
    final existing = widget.existing;
    if (existing != null) {
      for (final line in existing.lines) {
        if (!known.contains(line.productId)) {
          products.add(
            Product(
              id: line.productId,
              name: productName(widget.data, line.productId),
              code: '',
              unit: productUnit(widget.data, line.productId),
              sellingPriceMinorUnits: 0,
              boughtPriceMinorUnits: line.unitCostMinorUnits,
              isActive: false,
              createdAt: DateTime.fromMillisecondsSinceEpoch(0),
              updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
            ),
          );
          known.add(line.productId);
        }
      }
    }
    return products;
  }

  /// Suppliers selectable for a NEW order: archived suppliers are excluded.
  /// In edit mode the order's current supplier stays selectable even if it
  /// was archived after the draft was created.
  List<Supplier> get _pickableSuppliers {
    final suppliers = widget.data.suppliers
        .where((s) => !s.isArchived || s.id == widget.existing?.supplierId)
        .toList();
    return suppliers;
  }

  int get _liveTotalMinorUnits {
    var total = 0;
    for (final line in _lines) {
      final qty = MoneyUtils.stringToMilliunits(line.qty.text.trim());
      final cost = MoneyUtils.stringToMinorUnits(line.cost.text.trim());
      if (qty == null || cost == null) continue;
      total += MoneyUtils.tryLineTotalMinorUnits(cost, qty) ?? 0;
    }
    return total;
  }

  void _addLine() => setState(() => _lines.add(_PoLineDraft()));

  void _removeLine(int index) => setState(() {
        _lines.removeAt(index).dispose();
      });

  Future<void> _save() async {
    if (_supplierId == null) {
      setState(() => _error = 'Pick a supplier.');
      return;
    }
    if (_storeId == null) {
      setState(() => _error = 'Pick a receiving store.');
      return;
    }
    if (_lines.isEmpty) {
      setState(() => _error = 'Add at least one product line.');
      return;
    }
    final inputs = <PurchaseOrderLineInput>[];
    final seenProducts = <String>{};
    for (var i = 0; i < _lines.length; i++) {
      final line = _lines[i];
      final productId = line.productId;
      final qty = MoneyUtils.stringToMilliunits(line.qty.text.trim());
      final cost = MoneyUtils.stringToMinorUnits(line.cost.text.trim());
      final label = 'Line ${i + 1}';
      if (productId == null) {
        setState(() => _error = '$label: pick a product.');
        return;
      }
      if (!seenProducts.add(productId)) {
        setState(() => _error = '$label: duplicate product on the order.');
        return;
      }
      if (qty == null || qty <= 0) {
        setState(() => _error = '$label: enter a quantity greater than zero.');
        return;
      }
      if (cost == null || cost < 0) {
        setState(() => _error = '$label: enter a valid unit cost.');
        return;
      }
      inputs.add(
        PurchaseOrderLineInput(
          productId: productId,
          orderedMilliunits: qty,
          unitCostMinorUnits: cost,
          description: line.desc.text.trim().isEmpty
              ? null
              : line.desc.text.trim(),
        ),
      );
    }
    setState(() {
      _error = null;
      _saving = true;
    });
    try {
      final existing = widget.existing;
      if (existing == null) {
        await widget.orderRepository.createOrder(
          supplierId: _supplierId!,
          storeId: _storeId!,
          lines: inputs,
          notes: _notes.text.trim().isEmpty ? null : _notes.text.trim(),
          userId: widget.userId,
        );
      } else {
        await widget.orderRepository.updateDraftOrder(
          id: existing.id,
          supplierId: _supplierId,
          storeId: _storeId,
          lines: inputs,
          notes: _notes.text,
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
    final products = _pickableProducts;
    final suppliers = _pickableSuppliers;
    final stores = widget.data.stores;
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
                  Pressable(
                    onTap: () => Navigator.of(context).maybePop(),
                    child: Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppDesign.cardSoft,
                        border: Border.all(color: AppDesign.stroke),
                      ),
                      child: Icon(
                        CupertinoIcons.back,
                        size: 18,
                        color: AppDesign.textLo,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Text(
                    _editing ? 'Edit draft order' : 'New purchase order',
                    style: TextStyle(
                      color: AppDesign.textHi,
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.4,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
                children: [
                  PurchasingFieldLabel('Supplier'),
                  DropdownButtonFormField<String>(
                    initialValue: _supplierId,
                    decoration: purchasingInputDecoration('Select supplier'),
                    items: [
                      for (final s in suppliers)
                        DropdownMenuItem(
                          value: s.id,
                          child: Text(
                            s.isArchived ? '${s.name} (archived)' : s.name,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (v) => setState(() => _supplierId = v),
                  ),
                  const SizedBox(height: 14),
                  PurchasingFieldLabel('Receiving store'),
                  DropdownButtonFormField<String>(
                    initialValue: _storeId,
                    decoration: purchasingInputDecoration('Select store'),
                    items: [
                      for (final s in stores)
                        DropdownMenuItem(value: s.id, child: Text(s.name)),
                    ],
                    onChanged: (v) => setState(() => _storeId = v),
                  ),
                  const SizedBox(height: 14),
                  PurchasingFieldLabel('Order notes'),
                  TextField(
                    controller: _notes,
                    maxLines: 2,
                    decoration: purchasingInputDecoration('Optional'),
                  ),
                  const SizedBox(height: 18),
                  Row(
                    children: [
                      Text(
                        'Lines',
                        style: TextStyle(
                          color: AppDesign.textLo,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const Spacer(),
                      Pressable(
                        onTap: _saving ? null : _addLine,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(
                              AppDesign.radiusPill,
                            ),
                            color: AppDesign.accent.withValues(alpha: 0.12),
                            border: Border.all(
                              color: AppDesign.accent.withValues(alpha: 0.5),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                CupertinoIcons.add,
                                size: 14,
                                color: AppDesign.accent,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                'Add line',
                                style: TextStyle(
                                  color: AppDesign.accent,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  for (var i = 0; i < _lines.length; i++) ...[
                    _lineCard(i, products),
                    const SizedBox(height: 10),
                  ],
                  PurchasingCard(
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Order total',
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          MoneyUtils.formatBr(_liveTotalMinorUnits),
                          style: TextStyle(
                            color: AppDesign.textHi,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      _error!,
                      style: TextStyle(color: AppDesign.danger, fontSize: 13),
                    ),
                  ],
                  const SizedBox(height: 18),
                  GlowButton(
                    label: _editing ? 'Save draft' : 'Create draft order',
                    height: 48,
                    onPressed: _saving ? null : _save,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _lineCard(int index, List<Product> products) {
    final line = _lines[index];
    return PurchasingCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Line ${index + 1}',
                  style: TextStyle(
                    color: AppDesign.textLo,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (_lines.length > 1)
                Pressable(
                  onTap: _saving ? null : () => _removeLine(index),
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      CupertinoIcons.trash,
                      size: 16,
                      color: AppDesign.danger,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            initialValue: line.productId,
            decoration: purchasingInputDecoration('Product'),
            items: [
              for (final p in products)
                DropdownMenuItem(
                  value: p.id,
                  child: Text('${p.name} (${p.unit})',
                      overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (v) => setState(() => line.productId = v),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: line.qty,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  onChanged: (_) => setState(() {}),
                  decoration: purchasingInputDecoration('Qty'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  controller: line.cost,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  onChanged: (_) => setState(() {}),
                  decoration: purchasingInputDecoration('Unit cost'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: line.desc,
            decoration: purchasingInputDecoration('Line description (optional)'),
          ),
        ],
      ),
    );
  }
}
