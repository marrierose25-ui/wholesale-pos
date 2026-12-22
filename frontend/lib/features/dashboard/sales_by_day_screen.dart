import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../core/history/history.dart';
import '../../core/theme/data_kit/period.dart';
import '../sales/history/sale_history_source.dart';

/// Sales history drill-down (Round 3, C3): the shared history engine with
/// sale cards. The route and constructor stay the same for every caller.
class SalesByDayScreen extends StatelessWidget {
  final SaleRepository saleRepository;
  final User currentUser;
  final PickupRepository? pickupRepository;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? inventoryRepository;
  final BulkOrderRepository? bulkOrders;

  /// Fires after a sale is voided or edited so the shell can refresh.
  final VoidCallback? onSaleVoided;
  final DataPeriodPreset initialPeriod;

  const SalesByDayScreen({
    super.key,
    required this.saleRepository,
    required this.currentUser,
    this.pickupRepository,
    this.creditRepository,
    this.inventoryRepository,
    this.bulkOrders,
    this.onSaleVoided,
    this.initialPeriod = DataPeriodPreset.thisMonth,
  });

  /// '27 October 2026' — the day-heading format other screens reuse.
  static String formatDay(DateTime day) {
    const months = [
      'January',
      'February',
      'March',
      'April',
      'May',
      'June',
      'July',
      'August',
      'September',
      'October',
      'November',
      'December',
    ];
    return '${day.day} ${months[day.month - 1]} ${day.year}';
  }

  @override
  Widget build(BuildContext context) {
    return SalesHistoryScreen(
      deps: SaleScreensDeps(
        sales: saleRepository,
        currentUser: currentUser,
        pickups: pickupRepository,
        credit: creditRepository,
        bulkOrders: bulkOrders,
        inventory: inventoryRepository,
        onChanged: onSaleVoided,
      ),
      initialPeriod: initialPeriod,
    );
  }
}

/// One day's sales (dashboard "Revenue by day" bar tap): the same history
/// screen pinned to [day].
class DaySalesScreen extends StatefulWidget {
  final SaleRepository saleRepository;
  final User currentUser;
  final PickupRepository? pickupRepository;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? inventoryRepository;
  final BulkOrderRepository? bulkOrders;
  final DateTime day;

  /// Kept for callers that already loaded the day; the screen re-reads it so
  /// edits and voids show at once.
  final List<Sale> sales;
  final VoidCallback? onVoided;

  const DaySalesScreen({
    super.key,
    required this.saleRepository,
    required this.currentUser,
    this.pickupRepository,
    this.creditRepository,
    this.inventoryRepository,
    this.bulkOrders,
    required this.day,
    this.sales = const [],
    this.onVoided,
  });

  @override
  State<DaySalesScreen> createState() => _DaySalesScreenState();
}

class _DaySalesScreenState extends State<DaySalesScreen> {
  late final PeriodController _period = PeriodController()
    ..selectCustom(widget.day, widget.day);

  @override
  void dispose() {
    _period.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return HistoryScreen(
      title: SalesByDayScreen.formatDay(widget.day),
      source: SaleHistorySource(
        SaleScreensDeps(
          sales: widget.saleRepository,
          currentUser: widget.currentUser,
          pickups: widget.pickupRepository,
          credit: widget.creditRepository,
          bulkOrders: widget.bulkOrders,
          inventory: widget.inventoryRepository,
          onChanged: widget.onVoided,
        ),
      ),
      controller: _period,
      emptyText: 'No sales on this day',
    );
  }
}
