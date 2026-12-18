import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../../core/history/history.dart';
import '../../../core/pickers/customer_type_ahead.dart';
import '../../../core/theme/data_kit/period.dart';
import '../../../core/theme/ui_kit/ui_kit.dart';
import '../../../core/utils/date_formatter.dart';
import 'sale_preview_screen.dart';

/// Everything the sale history, preview and edit screens need. Built once by
/// the caller (dashboard, register, POS ⋮) and passed down.
class SaleScreensDeps {
  final SaleRepository sales;
  final User currentUser;
  final PickupRepository? pickups;
  final CreditRepository? credit;

  /// Needed by Edit items / Edit payments / Return items (to resolve each
  /// line's unit chain). Those menu items are hidden when it is null.
  final PosInventoryRepository? inventory;

  /// Fired after any change (edit, return, void) so other screens refresh.
  final VoidCallback? onChanged;

  const SaleScreensDeps({
    required this.sales,
    required this.currentUser,
    this.pickups,
    this.credit,
    this.inventory,
    this.onChanged,
  });

  bool get isOwner => currentUser.role == 'OWNER';

  bool get canSeeCost => currentUser.can('cost_profit');
}

/// "Cash", "Bank", "Credit", "Cash + Bank", "Cash + Credit"…
String salePaymentLabel(Sale sale) {
  final methods = <String>[];
  if (sale.payments.isEmpty) {
    methods.add(switch (sale.paymentMethod) {
      'BANK' => 'Bank',
      'LOAN' => 'Credit',
      'MIXED' => 'Mixed',
      _ => 'Cash',
    });
  } else {
    for (final m in const ['CASH', 'BANK', 'LOAN']) {
      if (sale.payments.any((p) => p.method == m && p.amountMinorUnits > 0)) {
        methods.add(switch (m) {
          'CASH' => 'Cash',
          'BANK' => 'Bank',
          _ => 'Credit',
        });
      }
    }
  }
  return methods.isEmpty ? 'Cash' : methods.join(' + ');
}

/// Sum of one tender method on [sale] (falls back to the header fields for
/// sales older than `sale_payments`).
int salePaidBy(Sale sale, String method) {
  if (sale.payments.isEmpty) {
    return sale.paymentMethod == method ? sale.totalMinorUnits : 0;
  }
  return sale.payments
      .where((p) => p.method == method)
      .fold<int>(0, (s, p) => s + p.amountMinorUnits);
}

/// Sales history over the shared history engine (Round 3, C3, mockup 01).
/// [day] pins the list to one Addis day (register day Sales tab); otherwise
/// the period button decides.
class SaleHistorySource implements HistorySource {
  final SaleScreensDeps deps;

  SaleHistorySource(this.deps);

  final Map<String, Sale> _byId = {};

  @override
  List<HistoryFilter> get filters => const [
    HistoryFilter('cash', 'Cash'),
    HistoryFilter('bank', 'Bank'),
    HistoryFilter('credit', 'Credit'),
    HistoryFilter('voided', 'Voided'),
    HistoryFilter('edited', 'Edited'),
  ];

  @override
  Future<List<HistoryEntry>> load(DateRange range) async {
    final sales = await deps.sales.getSales(
      userId: deps.currentUser.id,
      period: range,
    );
    return entriesFor(sales);
  }

  /// Builds the cards for already-loaded [sales] (used by the register day
  /// screen, which loads a single day itself).
  Future<List<HistoryEntry>> entriesFor(List<Sale> sales) async {
    final customers = <String, PosCustomer>{};
    final credit = deps.credit;
    if (credit != null) {
      try {
        for (final c in await credit.listCustomers()) {
          customers[c.id] = c;
        }
      } catch (_) {
        // Phone/number are decoration on the card; the sale still shows.
      }
    }
    _byId
      ..clear()
      ..addEntries(sales.map((s) => MapEntry(s.id, s)));
    return [for (final s in sales) entryFor(s, customers[s.customerId])];
  }

  static HistoryEntry entryFor(Sale sale, PosCustomer? customer) {
    final name = (sale.customerName ?? '').trim().isEmpty
        ? 'Walk-in Customer'
        : sale.customerName!.trim();
    final sub = customer == null ? '' : customerSubline(customer);
    final voided = sale.status == 'VOIDED';
    final chips = <StatusChipData>[
      StatusChipData(
        salePaymentLabel(sale),
        tone: sale.loanMinorUnits > 0 ? StatusTone.amber : StatusTone.green,
      ),
      if (sale.isEdited) const StatusChipData('Edited', tone: StatusTone.amber),
      if (sale.collectLater)
        const StatusChipData('Collect later', tone: StatusTone.blue),
      if (!voided && sale.hasPendingVoidRequest)
        const StatusChipData('Void waiting', tone: StatusTone.red),
    ];
    final keys = <String>{
      if (salePaidBy(sale, 'CASH') > 0) 'cash',
      if (salePaidBy(sale, 'BANK') > 0) 'bank',
      if (sale.loanMinorUnits > 0) 'credit',
      if (voided) 'voided',
      if (sale.isEdited) 'edited',
    };
    final time = toAddisAbabaTime(sale.createdAt);
    return HistoryEntry(
      id: sale.id,
      partyName: name,
      partyInitial: name.isEmpty ? '?' : name[0].toUpperCase(),
      partySub: sub,
      docNo: sale.receiptNumber,
      time: time,
      lines: [
        for (final item in sale.items)
          HistoryLine(
            label: item.productNameSnapshot,
            qtyText: item.quantityText,
            amountMinor: item.lineTotalMinorUnits,
          ),
      ],
      chips: chips,
      totalMinor: sale.totalMinorUnits,
      totalTone: voided
          ? HistoryTotalTone.greyStruck
          : sale.loanMinorUnits > 0
          ? HistoryTotalTone.amber
          : HistoryTotalTone.green,
      voidNote: voided
          ? 'Voided${sale.voidReason == null ? '' : ': ${sale.voidReason}'}'
          : null,
      searchText: [
        name,
        sub,
        sale.receiptNumber,
        sale.cashierName ?? '',
        for (final item in sale.items) item.productNameSnapshot,
      ].join(' ').toLowerCase(),
      filterKeys: keys,
      day: DateTime(time.year, time.month, time.day),
    );
  }

  @override
  HistorySummary summarize(List<HistoryEntry> visible) {
    var total = 0, cash = 0, bank = 0, credit = 0, count = 0;
    for (final e in visible) {
      final sale = _byId[e.id];
      if (sale == null || sale.status == 'VOIDED') continue;
      count++;
      total += sale.totalMinorUnits;
      cash += salePaidBy(sale, 'CASH');
      bank += salePaidBy(sale, 'BANK');
      credit += sale.loanMinorUnits;
    }
    return HistorySummary([
      HistorySummaryItem('$count sales', ''),
      HistorySummaryItem(
        'Total',
        formatMoney(total),
        tone: HistorySummaryTone.green,
      ),
      HistorySummaryItem('Cash', formatMoney(cash)),
      HistorySummaryItem('Bank', formatMoney(bank)),
      HistorySummaryItem(
        'Credit',
        formatMoney(credit),
        tone: HistorySummaryTone.amber,
      ),
    ]);
  }

  @override
  Future<void> open(BuildContext context, HistoryEntry entry) async {
    final sale = _byId[entry.id];
    if (sale == null) return;
    await openSalePreview(context, sale: sale, deps: deps);
  }
}

/// Sales history screen (the 'history' surface, dashboard drill-down, POS ⋮).
class SalesHistoryScreen extends StatelessWidget {
  final SaleScreensDeps deps;
  final DataPeriodPreset initialPeriod;
  final PeriodController? controller;

  const SalesHistoryScreen({
    super.key,
    required this.deps,
    this.initialPeriod = DataPeriodPreset.today,
    this.controller,
  });

  @override
  Widget build(BuildContext context) {
    return HistoryScreen(
      title: 'Sales history',
      source: SaleHistorySource(deps),
      initialPeriod: initialPeriod,
      controller: controller,
      emptyText: 'No sales in this period',
    );
  }
}
