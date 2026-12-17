import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import 'bulk_order_editor_screen.dart';
import 'package:wholesale_pos_app/core/feedback/friendly_error.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// F2 Bulk orders desk. Lists every order under five views — Open, To take,
/// Unpaid, Done, Cancelled — with search by customer, phone or order number.
/// Owners and `bulk_orders` staff create orders here; `bulk_orders_take`
/// staff open an order to tick released rows.
class BulkOrdersScreen extends StatefulWidget {
  final BulkOrderRepository repository;
  final User currentUser;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? posInventory;
  final VoidCallback? onDataChanged;

  /// Optional initial tab index (dashboard tile opens on Unpaid).
  final int initialTab;

  /// When set, writing a tab index switches the visible tab — the
  /// dashboard "Bulk orders unpaid" tile writes 2 (Unpaid).
  final ValueNotifier<int>? tabRequest;

  const BulkOrdersScreen({
    super.key,
    required this.repository,
    required this.currentUser,
    this.creditRepository,
    this.posInventory,
    this.onDataChanged,
    this.initialTab = 0,
    this.tabRequest,
  });

  @override
  State<BulkOrdersScreen> createState() => _BulkOrdersScreenState();
}

class _BulkOrdersScreenState extends State<BulkOrdersScreen> {
  static const _tabs = ['Open', 'To take', 'Unpaid', 'Done', 'Cancelled'];

  int _tab = 0;
  bool _loading = true;
  String? _error;
  List<BulkOrder> _orders = const [];
  final _search = TextEditingController();

  bool get _canEnter => widget.currentUser.can('bulk_orders');

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab.clamp(0, _tabs.length - 1);
    widget.tabRequest?.addListener(_onTabRequest);
    _load();
  }

  void _onTabRequest() {
    final i = widget.tabRequest?.value;
    if (i == null || i < 0 || i >= _tabs.length) return;
    setState(() => _tab = i);
  }

  @override
  void dispose() {
    widget.tabRequest?.removeListener(_onTabRequest);
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final orders = await widget.repository.list(
        search: _search.text.trim().isEmpty ? null : _search.text.trim(),
      );
      if (!mounted) return;
      setState(() {
        _orders = orders;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = friendlyError(e);
        _loading = false;
      });
    }
  }

  bool _untakenGtZero(BulkOrder o) => o.lines.any(
    (l) =>
        !l.isDeleted &&
        BulkOrderMath.untaken(l, o.takes) > 0,
  );

  bool _fullyTakenAndPaid(BulkOrder o) =>
      o.isOpen &&
      o.itemsBalance == 0 &&
      o.workersBalance == 0 &&
      o.lines.every(
        (l) =>
            l.isDeleted ||
            BulkOrderMath.untaken(l, o.takes) == 0,
      ) &&
      o.lines.isNotEmpty;

  List<BulkOrder> get _visible {
    switch (_tab) {
      case 0:
        return _orders.where(
          (o) => o.isOpen && !o.isChecked,
        ).toList();
      case 1:
        return _orders.where(
          (o) => o.isOpen && o.isReleased && _untakenGtZero(o),
        ).toList();
      case 2:
        return _orders.where(
          (o) => o.isOpen && o.isChecked && o.balance > 0,
        ).toList();
      case 3:
        return _orders.where(_fullyTakenAndPaid).toList();
      default:
        return _orders.where((o) => o.isCancelled).toList();
    }
  }

  String _paymentChip(BulkOrder o) {
    if (o.itemsBalance == 0 && o.workersBalance == 0 && o.isChecked) {
      return 'Paid';
    }
    if (o.itemsPaid + o.workersPaid > 0) return 'Partial';
    return 'Unpaid';
  }

  String _takenChip(BulkOrder o) {
    var untaken = 0;
    var active = 0;
    for (final l in o.lines) {
      if (l.isDeleted) continue;
      active += BulkOrderMath.activeQty(l);
      untaken += BulkOrderMath.untaken(l, o.takes);
    }
    if (active == 0) return '—';
    if (untaken == 0) return 'Taken';
    return 'Partial';
  }

  Future<void> _openEditor({BulkOrder? order}) async {
    final result = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => BulkOrderEditorScreen(
          repository: widget.repository,
          creditRepository: widget.creditRepository,
          posInventory: widget.posInventory,
          currentUser: widget.currentUser,
          order: order,
        ),
      ),
    );
    if (result == true) {
      widget.onDataChanged?.call();
      await _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    final orders = _visible;
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: const AppTopBar(title: 'Bulk orders'),
      floatingActionButton: _canEnter
          ? FloatingActionButton.extended(
              onPressed: () => _openEditor(),
              backgroundColor: AppDesign.primary,
              foregroundColor: Colors.white,
              icon: const Icon(CupertinoIcons.add, size: 18),
              label: const Text('New bulk order'),
            )
          : null,
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: TextField(
              controller: _search,
              decoration: const InputDecoration(
                labelText: 'Search customer, phone or number',
              ),
              onSubmitted: (_) => _load(),
              onChanged: (_) => _load(),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: AppPillBar(
              items: [for (final tab in _tabs) AppPillItem(tab)],
              selectedIndex: _tab,
              onSelect: (i) => setState(() => _tab = i),
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                _error!,
                style: const TextStyle(color: AppDesign.danger),
              ),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CupertinoActivityIndicator())
                : orders.isEmpty
                ? const EmptyState('No bulk orders')
                : DataList(
                    columns: const ['Total', 'Status'],
                    rows: [
                      for (final o in orders)
                        DataListRow(
                          primary: o.customerName ?? 'Customer',
                          secondary:
                              '${o.numberLabel} · ${o.createdAt.toLocal().toString().split(' ').first}',
                          values: [
                            MoneyUtils.formatBr(o.grandTotal),
                            _chips(o),
                          ],
                          onTap: () => _openEditor(order: o),
                        ),
                    ],
                    emptyText: 'No bulk orders',
                  ),
          ),
        ],
      ),
    );
  }

  String _chips(BulkOrder o) {
    final chips = <String>[
      if (o.isChecked) 'Checked',
      if (o.isReleased) 'Released',
      _paymentChip(o),
      _takenChip(o),
    ];
    return chips.join(' · ');
  }
}
