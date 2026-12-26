import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../../core/history/history.dart';
import '../../../core/pickers/customer_type_ahead.dart';
import '../../../core/theme/data_kit/period.dart';
import '../../../core/theme/ui_kit/ui_kit.dart';
import '../../../core/utils/date_formatter.dart';
import '../../../core/utils/plural.dart';
import '../../bulk_orders/bulk_order_editor_screen.dart';
import 'sale_preview_screen.dart';

/// Everything the sale history, preview and edit screens need. Built once by
/// the caller (dashboard, register, POS ⋮) and passed down.
class SaleScreensDeps {
  final SaleRepository sales;
  final User currentUser;
  final PickupRepository? pickups;
  final CreditRepository? credit;

  /// Fakturs appear in Sales history. When null, no fakturs are
  /// loaded.
  final BulkOrderRepository? bulkOrders;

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
    this.bulkOrders,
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
      'LOAN' => 'Loan',
      'MIXED' => 'Mixed',
      _ => 'Cash',
    });
  } else {
    for (final m in const ['CASH', 'BANK', 'LOAN']) {
      if (sale.payments.any((p) => p.method == m && p.amountMinorUnits > 0)) {
        methods.add(switch (m) {
          'CASH' => 'Cash',
          'BANK' => 'Bank',
          _ => 'Loan',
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

/// What was paid by [method] after collect-later refunds. Used
/// only for display and summing; edit dialogs use [salePaidBy] (the amounts
/// really paid).
int salePaidByAfterRefunds(Sale sale, String method) {
  final paid = salePaidBy(sale, method);
  final net = paid - sale.refundedBy(method);
  return net;
}

/// The customer name shown for a sale follows the customer's
/// CURRENT directory name; the stored snapshot is the fallback and Berari
/// is the final fallback.
String saleCustomerName(Sale sale, PosCustomer? customer) {
  final id = (sale.customerId ?? '').trim();
  if (id.isNotEmpty &&
      customer != null &&
      customer.id == id &&
      customer.name.trim().isNotEmpty) {
    return customer.name.trim();
  }
  if (id == 'walk-in') return 'Berari';
  if (id == 'giveaway') return 'Home/Giveaway';
  final snapshot = (sale.customerName ?? '').trim();
  return snapshot.isEmpty ? 'Berari' : snapshot;
}

/// Sales history over the shared history engine.
/// [day] pins the list to one Addis day (register day Sales tab); otherwise
/// the period button decides.
class SaleHistorySource implements HistorySource {
  final SaleScreensDeps deps;

  SaleHistorySource(this.deps);

  final Map<String, Sale> _byId = {};
  final Map<String, BulkOrder> _byOrder = {};

  @override
  List<HistoryFilter> get filters => const [
    HistoryFilter('cash', 'Cash'),
    HistoryFilter('bank', 'Bank'),
    HistoryFilter('loan', 'Loan'),
    HistoryFilter('free', 'Free'),
    HistoryFilter('voided', 'Voided'),
    HistoryFilter('edited', 'Edited'),
    HistoryFilter('faktur', 'Faktur'),
  ];

  @override
  Future<List<HistoryEntry>> load(DateRange range) async {
    final sales = await deps.sales.getSales(
      userId: deps.currentUser.id,
      period: range,
    );
    final entries = await entriesFor(sales);
    final bulk = deps.bulkOrders;
    if (bulk != null) {
      try {
        final customers = <String, PosCustomer>{};
        final credit = deps.credit;
        if (credit != null) {
          for (final c in await credit.listCustomers()) {
            customers[c.id] = c;
          }
        }
        final orders = await bulk.list();
        for (final o in orders) {
          if (o.isCancelled || !range.contains(o.createdAt)) continue;
          _byOrder['faktur:${o.id}'] = o;
          entries.add(fakturEntry(o, customers[o.customerId]));
        }
      } catch (_) {
        // A failed faktur read must not hide the cash sales.
      }
    }
    return entries;
  }

  /// One Sales-history card for a faktur (M8 payment chip,
  /// workers' price as a final line, own grand total, 'faktur' filter key).
  static HistoryEntry fakturEntry(BulkOrder o, PosCustomer? customer) {
    final name = (customer?.name ?? o.customerName ?? '').trim().isEmpty
        ? 'Customer'
        : (customer?.name ?? o.customerName)!.trim();
    final balance = o.balance;
    final paid = o.itemsPaid + o.workersPaid;
    final paymentChip = balance == 0
        ? const StatusChipData('Paid', tone: StatusTone.green)
        : paid > 0
        ? StatusChipData(
            'Part paid · owes ${formatMoney(balance)}',
            tone: StatusTone.amber,
          )
        : const StatusChipData('Not paid', tone: StatusTone.amber);
    final live = o.lines.where((l) => !l.isDeleted).toList()
      ..sort((a, b) => a.lineNo.compareTo(b.lineNo));
    final time = toAddisAbabaTime(o.createdAt);
    return HistoryEntry(
      id: 'faktur:${o.id}',
      partyName: name,
      partyInitial: name.characters.first.toUpperCase(),
      partySub: customer == null ? '' : customerSubline(customer),
      docNo: o.numberLabel,
      time: time,
      lines: [
        for (final l in live)
          HistoryLine(
            label: l.productNameSnapshot,
            qtyText:
                '${MoneyUtils.milliunitsToString(BulkOrderMath.activeQty(l))} '
                        '${l.unitLabel ?? ''}'
                    .trim(),
            amountMinor: BulkOrderMath.lineItemsTotal(l),
          ),
        if (o.workersTotal > 0)
          HistoryLine(
            label: "Workers' price",
            qtyText: '',
            amountMinor: o.workersTotal,
          ),
        if (o.frontBalance > 0)
          HistoryLine(
            label: 'የፊት ቀሪ',
            qtyText: '',
            amountMinor: o.frontBalance,
          ),
      ],
      chips: [
        const StatusChipData('Faktur', tone: StatusTone.blue),
        paymentChip,
      ],
      totalMinor: o.grandTotal,
      totalTone: balance > 0 ? HistoryTotalTone.amber : HistoryTotalTone.green,
      searchText: [
        name,
        o.numberLabel,
        for (final l in live) l.productNameSnapshot,
      ].join(' ').toLowerCase(),
      filterKeys: const {'faktur'},
      day: DateTime(time.year, time.month, time.day),
    );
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
    final name = saleCustomerName(sale, customer);
    final sub = customer == null ? '' : customerSubline(customer);
    final voided = sale.status == 'VOIDED';
    final chips = <StatusChipData>[
      if (sale.customerId == 'giveaway')
        StatusChipData('${sale.totalMinorUnits == 0 ? 'Free' : 'Home use'}: ${sale.items.isEmpty ? '' : sale.items.first.notes ?? ''}', tone: StatusTone.green),
      if (sale.customerId == 'giveaway' && sale.totalMinorUnits == 0)
        ...[]
      else if (sale.loanAfterRefundsMinorUnits > 0) ...[
        if (salePaidByAfterRefunds(sale, 'CASH') > 0)
          const StatusChipData('Cash', tone: StatusTone.green),
        if (salePaidByAfterRefunds(sale, 'BANK') > 0)
          const StatusChipData('Bank', tone: StatusTone.green),
        StatusChipData('Loan ${formatMoney(sale.loanAfterRefundsMinorUnits)}', tone: StatusTone.amber),
      ] else
        StatusChipData(salePaymentLabel(sale), tone: StatusTone.green),
      if (sale.isEdited) const StatusChipData('Edited', tone: StatusTone.amber),
      if (sale.collectLater)
        const StatusChipData('ቀሪ እቃ', tone: StatusTone.blue),
      if (!voided && sale.hasPendingVoidRequest)
        const StatusChipData('Void waiting', tone: StatusTone.red),
    ];
    final keys = <String>{
      if (sale.customerId == 'giveaway') 'free',
      if (salePaidByAfterRefunds(sale, 'CASH') > 0) 'cash',
      if (salePaidByAfterRefunds(sale, 'BANK') > 0) 'bank',
      if (sale.loanAfterRefundsMinorUnits > 0) 'loan',
      if (voided) 'voided',
      if (sale.isEdited) 'edited',
    };
    final time = toAddisAbabaTime(sale.createdAt);
    return HistoryEntry(
      id: sale.id,
      partyName: name,
      partyInitial: name.isEmpty ? '?' : name.characters.first.toUpperCase(),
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
      totalMinor: sale.revenueAfterRefundsMinorUnits,
      totalTone: voided
          ? HistoryTotalTone.greyStruck
          : sale.loanAfterRefundsMinorUnits > 0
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
      final order = _byOrder[e.id];
      if (order != null) {
        // A faktur counts as one sale; Paid adds what was paid
        // on it, Owed its balance.
        count++;
        total += order.itemsTotal + order.workersTotal;
        for (final p in order.payments) {
          final sign = p.isPayment ? 1 : -1;
          if (p.isCash) {
            cash += sign * p.amountMinorUnits;
          } else {
            bank += sign * p.amountMinorUnits;
          }
        }
        // Unpaid faktur balances are not loan tenders.
        continue;
      }
      final sale = _byId[e.id];
      if (sale == null || sale.status == 'VOIDED') continue;
      count++;
      total += sale.revenueAfterRefundsMinorUnits;
      cash += salePaidByAfterRefunds(sale, 'CASH');
      bank += salePaidByAfterRefunds(sale, 'BANK');
      credit += sale.loanAfterRefundsMinorUnits;
    }
    return HistorySummary([
      HistorySummaryItem(plural(count, 'sale'), ''),
      HistorySummaryItem(
        'Total',
        formatMoney(total),
        tone: HistorySummaryTone.green,
      ),
      HistorySummaryItem('Cash', formatMoney(cash)),
      HistorySummaryItem('Bank', formatMoney(bank)),
      HistorySummaryItem(
        'Loan',
        formatMoney(credit),
        tone: HistorySummaryTone.amber,
      ),
    ]);
  }

  @override
  Future<void> open(BuildContext context, HistoryEntry entry) async {
    final order = _byOrder[entry.id];
    if (order != null && deps.bulkOrders != null) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => BulkOrderEditorScreen(
            repository: deps.bulkOrders!,
            creditRepository: deps.credit,
            posInventory: deps.inventory,
            currentUser: deps.currentUser,
            order: order,
          ),
        ),
      );
      deps.onChanged?.call();
      return;
    }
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
