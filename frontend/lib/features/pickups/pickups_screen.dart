import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:printing/printing.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/templates/pickup_slip_print.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';

/// Launches the swap checkout for [order]: the owner confirms the refund on
/// the pickups screen, then this callback opens the sale form in swap mode
/// (same customer, collect-later, CASH tender pre-filled with the refund).
/// Provided by the shell, which owns the sale/shift/inventory repositories.
typedef PickupSwapLauncher = Future<void> Function(
  BuildContext context, {
  required WaitingPickupOrder order,
  required Map<String, int> cancelMilliunits,
  required int refundMinor,
});

/// F1 Pickups desk. Cashiers with the `pickups` tick record what a customer
/// collected; owners can cancel a remainder or swap it for a replacement sale.
class PickupsScreen extends StatefulWidget {
  final PickupRepository repository;
  final User currentUser;
  final VoidCallback? onDataChanged;

  /// Owner-only swap entry point. Null hides the Swap button (e.g. a backend
  /// without the sale checkout wired in).
  final PickupSwapLauncher? swapLauncher;

  const PickupsScreen({
    super.key,
    required this.repository,
    required this.currentUser,
    this.onDataChanged,
    this.swapLauncher,
  });

  @override
  State<PickupsScreen> createState() => _PickupsScreenState();
}

class _PickupsScreenState extends State<PickupsScreen> {
  final _search = TextEditingController();
  List<WaitingPickupOrder> _orders = const [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final orders = await widget.repository.listWaiting(search: _search.text);
      if (!mounted) return;
      setState(() {
        _orders = orders;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppBar(
        backgroundColor: AppDesign.bg,
        foregroundColor: AppDesign.textHi,
        title: const Text(
          'Pickups',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: TextField(
              controller: _search,
              decoration: const InputDecoration(
                labelText: 'Search customer or receipt',
              ),
              onSubmitted: (_) => _load(),
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                _error!,
                style: TextStyle(color: AppDesign.danger, fontSize: 13),
              ),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CupertinoActivityIndicator())
                : _orders.isEmpty
                ? const EmptyState('Nothing waiting for pickup')
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: _orders.length,
                    itemBuilder: (context, index) {
                      final order = _orders[index];
                      return Material(
                        color: Colors.transparent,
                        child: ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            order.customerName,
                            style: const TextStyle(fontSize: 14),
                          ),
                          subtitle: Text(
                            '${order.receiptNumber} · '
                            '${order.saleDate.toLocal().toString().split(' ').first} · '
                            '${order.waitingItemCount} item(s)',
                            style: TextStyle(
                              color: AppDesign.textLo,
                              fontSize: 12,
                            ),
                          ),
                          onTap: () async {
                            await Navigator.of(context).push(
                              CupertinoPageRoute(
                                builder: (_) => PickupDetailScreen(
                                  order: order,
                                  repository: widget.repository,
                                  currentUser: widget.currentUser,
                                  swapLauncher: widget.swapLauncher,
                                ),
                              ),
                            );
                            await _load();
                            widget.onDataChanged?.call();
                          },
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

/// One collect-later sale's lines and append-only history.
class PickupDetailScreen extends StatefulWidget {
  final WaitingPickupOrder order;
  final PickupRepository repository;
  final User currentUser;
  final PickupSwapLauncher? swapLauncher;

  const PickupDetailScreen({
    super.key,
    required this.order,
    required this.repository,
    required this.currentUser,
    this.swapLauncher,
  });

  @override
  State<PickupDetailScreen> createState() => _PickupDetailScreenState();
}

class _PickupDetailScreenState extends State<PickupDetailScreen> {
  static const _refundMethods = ['CASH', 'BANK', 'LOAN'];

  final Map<String, TextEditingController> _controllers = {};
  List<PickupHistoryRow> _history = const [];
  List<PickupWarehouseStore> _warehouseStores = const [];
  String _refundMethod = 'CASH';
  String? _error;
  bool _busy = false;

  bool get _isOwner => widget.currentUser.role == 'OWNER';

  @override
  void initState() {
    super.initState();
    for (final line in widget.order.lines) {
      _controllers[line.saleItemId] = TextEditingController(
        text: MoneyUtils.milliunitsToString(line.waitingMilliunits),
      );
    }
    _loadHistory();
    _loadWarehouseStores();
  }

  Future<void> _loadWarehouseStores() async {
    try {
      final stores = await widget.repository.listWarehouseStores();
      if (mounted) setState(() => _warehouseStores = stores);
    } catch (_) {
      // A cashier without store access simply sees no warehouse choice.
    }
  }

  int? _lineQty(WaitingPickupLine line) {
    final text = _controllers[line.saleItemId]!.text.trim();
    if (text.isEmpty) return 0;
    return MoneyUtils.stringToMilliunits(text);
  }

  Future<void> _handOverLine(WaitingPickupLine line) async {
    final qty = _lineQty(line);
    if (qty == null || qty <= 0 || qty > line.freeMilliunits) {
      setState(() {
        _error = line.atWarehouseMilliunits > 0
            ? 'Hand over must be 1..${_qty(line.freeMilliunits)} '
                  '(${_qty(line.atWarehouseMilliunits)} at warehouse).'
            : 'Take-now must be 1..${_qty(line.waitingMilliunits)}.';
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.repository.recordPickup(
        saleId: widget.order.saleId,
        quantitiesMilliunits: {line.saleItemId: qty},
        userId: widget.currentUser.id,
      );
      if (mounted) await _offerPickupSlip(line, qty);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$e';
        });
      }
    }
  }

  Future<void> _offerPickupSlip(WaitingPickupLine line, int qty) async {
    final model = PickupSlipModel(
      receiptNumber: widget.order.receiptNumber,
      customerName: widget.order.customerName,
      date: widget.order.saleDate,
      collected: [
        PickupSlipLine(item: line.productName, qty: _qty(qty)),
      ],
      waiting: [
        for (final l in widget.order.lines)
          if (l.waitingMilliunits - (l.saleItemId == line.saleItemId ? qty : 0) > 0)
            PickupSlipLine(
              item: l.productName,
              qty: _qty(
                l.waitingMilliunits - (l.saleItemId == line.saleItemId ? qty : 0),
              ),
            ),
      ],
    );
    final printNow = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Pickup recorded'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Done'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Print slip'),
          ),
        ],
      ),
    );
    if (printNow == true) {
      try {
        await Printing.layoutPdf(
          onLayout: (format) async {
            final doc = await buildPickupSlipPrint(
              model: model,
              header: await loadPrintHeader(),
            );
            return doc.save();
          },
          name: printFileName('PickupSlip', widget.order.receiptNumber),
        );
      } catch (_) {
        // A cancelled or failed print never blocks the pickup.
      }
    }
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _sendLine(WaitingPickupLine line) async {
    final qty = _lineQty(line);
    if (qty == null || qty <= 0 || qty > line.freeMilliunits) {
      setState(() {
        _error = line.atWarehouseMilliunits > 0
            ? 'Send must be 1..${_qty(line.freeMilliunits)} '
                  '(${_qty(line.atWarehouseMilliunits)} at warehouse).'
            : 'Send must be 1..${_qty(line.waitingMilliunits)}.';
      });
      return;
    }
    if (_warehouseStores.isEmpty) {
      setState(() => _error = 'Choose a warehouse store first.');
      return;
    }
    var selected = _warehouseStores.first.id;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: const Text('Send to warehouse'),
          content: DropdownButtonFormField<String>(
            initialValue: selected,
            decoration: const InputDecoration(labelText: 'Warehouse store'),
            items: [
              for (final store in _warehouseStores)
                DropdownMenuItem(value: store.id, child: Text(store.name)),
            ],
            onChanged: (value) {
              if (value != null) {
                setDialogState(() => selected = value);
              }
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Send'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.repository.sendToWarehouse(
        saleId: widget.order.saleId,
        quantitiesMilliunits: {line.saleItemId: qty},
        warehouseStoreId: selected,
        userId: widget.currentUser.id,
      );
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  void dispose() {
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _loadHistory() async {
    final rows = await widget.repository.listHistory(
      saleId: widget.order.saleId,
    );
    if (!mounted) return;
    setState(() => _history = rows);
  }

  /// The exact refund cancelRemainder/swap will return for [cancel] — the
  /// same largest-remainder share math, fed by each line's revenue after
  /// its header-discount share.
  int _previewRefund(Map<String, int> cancel) {
    final selected =
        widget.order.lines
            .where((line) => (cancel[line.saleItemId] ?? 0) > 0)
            .toList()
          ..sort((a, b) => a.saleItemId.compareTo(b.saleItemId));
    final shares = CollectLaterMath.cancelRefundShares([
      for (final line in selected)
        (
          revenueMinor: line.revenueMinorUnits,
          qtyMilliunits: cancel[line.saleItemId]!,
          orderedMilliunits: line.orderedMilliunits,
        ),
    ]);
    return shares.fold<int>(0, (sum, share) => sum + share);
  }

  Map<String, int> get _waitingCancel => {
    for (final line in widget.order.lines)
      if (line.waitingMilliunits > 0) line.saleItemId: line.waitingMilliunits,
  };

  Future<void> _cancelRemainder() async {
    final cancel = _waitingCancel;
    if (cancel.isEmpty) return;
    final refund = _previewRefund(cancel);
    final method = _refundMethod;
    final confirm = await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: const Text('Cancel remainder?'),
        content: Text(
          'Stock returns to the shelf and the customer is refunded '
          '${MoneyUtils.formatBr(refund)} by $method. '
          'The sale lines stay in history.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Back'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Cancel remainder'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.repository.cancelRemainder(
        saleId: widget.order.saleId,
        cancelMilliunits: cancel,
        refundMethod: method,
        userId: widget.currentUser.id,
      );
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$e';
        });
      }
    }
  }

  Future<void> _swap() async {
    final launcher = widget.swapLauncher;
    final cancel = _waitingCancel;
    if (launcher == null || cancel.isEmpty) return;
    final refund = _previewRefund(cancel);
    final confirm = await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: const Text('Swap remainder?'),
        content: Text(
          'The waiting quantity is cancelled, ${MoneyUtils.formatBr(refund)} '
          'is refunded in cash, and a new collect-later sale for the same '
          'customer opens in checkout.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Back'),
          ),
          CupertinoDialogAction(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Continue to sale'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    await launcher(
      context,
      order: widget.order,
      cancelMilliunits: cancel,
      refundMinor: refund,
    );
    if (mounted) {
      await _loadHistory();
      setState(() {});
    }
  }

  String _qty(int milliunits) => MoneyUtils.milliunitsToString(milliunits);

  @override
  Widget build(BuildContext context) {
    final owner = _isOwner;
    // A swap keeps the sale's customer; pre-directory sales have none, so
    // they can be cancelled but not swapped.
    final canSwap =
        owner && widget.swapLauncher != null && widget.order.customerId != null;
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppBar(
        backgroundColor: AppDesign.bg,
        foregroundColor: AppDesign.textHi,
        title: Text(
          widget.order.receiptNumber,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
        ),
        actions: [
          PrintActions(
            tooltip: 'Print slip',
            fileName: printFileName('PickupSlip', widget.order.receiptNumber),
            buildDocument: () async => buildPickupSlipPrint(
              model: PickupSlipModel.fromOrder(widget.order),
              header: await loadPrintHeader(),
            ),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          SectionCard(
            title: 'Lines',
            child: Column(
              children: [
                for (final line in widget.order.lines)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                line.productName,
                                style: const TextStyle(fontSize: 14),
                              ),
                            ),
                            SizedBox(
                              width: 110,
                              child: TextField(
                                controller: _controllers[line.saleItemId],
                                enabled: !_busy,
                                keyboardType:
                                    const TextInputType.numberWithOptions(
                                      decimal: true,
                                    ),
                                decoration: const InputDecoration(
                                  labelText: 'Take now',
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 12,
                          children: [
                            _qtyChip('Ordered', line.orderedMilliunits),
                            _qtyChip('Collected', line.collectedMilliunits),
                            _qtyChip('Cancelled', line.cancelledMilliunits),
                            _qtyChip('Waiting', line.waitingMilliunits),
                            if (line.atWarehouseMilliunits > 0)
                              Text(
                                'At warehouse: ${_qty(line.atWarehouseMilliunits)}',
                                style: TextStyle(
                                  color: AppDesign.accent,
                                  fontSize: 11,
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton(
                                onPressed: _busy
                                    ? null
                                    : () => _handOverLine(line),
                                child: const Text('Hand over'),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: OutlinedButton(
                                onPressed: _busy
                                    ? null
                                    : () => _sendLine(line),
                                child: const Text('Send to warehouse'),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          if (owner) ...[
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _refundMethod,
                    decoration: const InputDecoration(
                      labelText: 'Refund method',
                    ),
                    items: [
                      for (final method in _refundMethods)
                        DropdownMenuItem(value: method, child: Text(method)),
                    ],
                    onChanged: _busy
                        ? null
                        : (value) => setState(() => _refundMethod = value!),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
          ],
          if (owner) ...[
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: _busy ? null : _cancelRemainder,
              child: const Text('Cancel remainder'),
            ),
          ],
          if (canSwap) ...[
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: _busy ? null : _swap,
              child: const Text('Swap for a new sale'),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(
              _error!,
              style: TextStyle(color: AppDesign.danger, fontSize: 13),
            ),
          ],
          const SizedBox(height: 20),
          SectionCard(
            title: 'History',
            child: Column(
              children: [
                for (final row in _history)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${row.kind} · '
                                '${row.actorName ?? row.createdBy} · '
                                '${row.createdAt.toLocal().toString().split(' ').first}',
                                style: const TextStyle(fontSize: 13),
                              ),
                              if (row.refundMinorUnits > 0)
                                Text(
                                  'refund ${MoneyUtils.formatBr(row.refundMinorUnits)}'
                                  '${row.refundMethod != null ? ' ${row.refundMethod}' : ''}',
                                  style: TextStyle(
                                    color: AppDesign.textLo,
                                    fontSize: 11,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        Text(
                          _qty(row.quantityMilliunits),
                          style: const TextStyle(fontSize: 13),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _qtyChip(String label, int milliunits) {
    return Padding(
      padding: const EdgeInsets.only(right: 12),
      child: Text(
        '$label ${_qty(milliunits)}',
        style: TextStyle(color: AppDesign.textLo, fontSize: 11),
      ),
    );
  }
}
