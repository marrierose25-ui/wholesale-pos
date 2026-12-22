import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../core/feedback/feedback.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/print_table.dart';
import 'package:pdf/widgets.dart' as pw;

import '../../core/shell/refreshable_tab.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../credit/customer_credit_screen.dart';
import '../../core/utils/date_formatter.dart';

/// Customers (Round 3, E1, mockup 26): the POS customer directory. Every
/// sale is booked against a record from this list, so names and phones are
/// kept here once. Balances come from [CreditRepository], so this list and
/// the customer credit page can never disagree. Tap a row → the customer's
/// credit page.
class CustomersScreen extends StatefulWidget {
  final CreditRepository creditRepository;
  final User currentUser;
  final VoidCallback? onDataChanged;
  final ShiftRepository? shiftRepository;
  final BulkOrderRepository? bulkOrders;
  final SaleRepository? saleRepository;

  /// Credit desk mode: title "Credit" and the "Owes money" pill selected.
  final bool owesOnly;

  const CustomersScreen({
    super.key,
    required this.creditRepository,
    required this.currentUser,
    this.onDataChanged,
    this.shiftRepository,
    this.bulkOrders,
    this.saleRepository,
    this.owesOnly = false,
  });

  @override
  State<CustomersScreen> createState() => _CustomersScreenState();
}

class _CustomersScreenState extends State<CustomersScreen>
    with RefreshableTab<CustomersScreen> {
  @override
  void refreshTab() {
    _load();
  }

  List<PosCustomer> _customers = const [];
  Map<String, int> _outstanding = const {};
  Map<String, String?> _fakturCity = const {};
  bool _loading = true;
  String? _error;
  final TextEditingController _search = TextEditingController();
  late int _pill = widget.owesOnly ? 1 : 0;

  late final CustomerScreensDeps _deps = CustomerScreensDeps(
    credit: widget.creditRepository,
    currentUser: widget.currentUser,
    shifts: widget.shiftRepository,
    bulkOrders: widget.bulkOrders,
    sales: widget.saleRepository,
    onChanged: widget.onDataChanged,
  );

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
    try {
      final results = await Future.wait([
        widget.creditRepository.listCustomers(),
        widget.creditRepository.listCustomerCredits(),
      ]);
      if (!mounted) return;
      final credits = results[1] as List<CustomerCredit>;
      var fakturCity = <String, String?>{};
      final bulk = widget.bulkOrders;
      if (bulk != null) {
        try {
          final cities = await bulk.listCities();
          final onList = await bulk.listBulkCustomers();
          final cityNames = {for (final c in cities) c.id: c.name};
          fakturCity = {
            for (final b in onList)
              b.customer.id: b.cityId == null ? null : cityNames[b.cityId],
          };
        } catch (_) {
          fakturCity = const {};
        }
      }
      if (!mounted) return;
      setState(() {
        _customers = results[0] as List<PosCustomer>;
        _outstanding = {
          for (final c in credits) c.customer.id: c.outstandingMinorUnits,
        };
        _fakturCity = fakturCity;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = friendlyError(e);
      });
    }
  }

  int _owes(PosCustomer c) => _outstanding[c.id] ?? 0;

  /// D7: a faktur customer's sub-line is "{phone} · Faktur · {City}".
  String _customerSub(PosCustomer c) {
    if (c.id == 'walk-in') return 'Walk-in · cash or bank only';
    if (_fakturCity.containsKey(c.id)) {
      final city = (_fakturCity[c.id] ?? '').trim();
      return [
        if ((c.phone ?? '').trim().isNotEmpty) c.phone!.trim(),
        'Faktur',
        if (city.isNotEmpty) city,
      ].join(' · ');
    }
    return c.phone ?? '';
  }

  List<PosCustomer> get _visible {
    final q = _search.text.trim().toLowerCase();
    final list = [
      for (final c in _customers)
        if ((_pill == 0 || _owes(c) > 0) &&
            (q.isEmpty ||
                c.name.toLowerCase().contains(q) ||
                (c.phone ?? '').toLowerCase().contains(q) ||
                c.matchesNumberQuery(q)))
          c,
    ];
    list.sort((a, b) {
      // Round 5 B1: Berari (walk-in) is always row 1.
      if (a.id == 'walk-in' && b.id != 'walk-in') return -1;
      if (b.id == 'walk-in' && a.id != 'walk-in') return 1;
      final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      return byName == 0 ? a.id.compareTo(b.id) : byName;
    });
    return list;
  }

  Future<void> _newCustomer() async {
    final saved = await showCustomerEditor(
      context,
      credit: widget.creditRepository,
      others: _customers,
    );
    if (saved) {
      widget.onDataChanged?.call();
      await _load();
    }
  }

  Future<void> _open(PosCustomer c) async {
    await openCustomerCredit(context, customer: c, deps: _deps);
    if (mounted) await _load();
  }

  static String _date(DateTime d) => formatAddisDate(d);

  Future<pw.Document> _printList() async {
    final rows = _visible;
    return buildTablePrint(
      title: widget.owesOnly ? 'Credit customers' : 'Customers',
      header: await loadPrintHeader(),
      headers: const ['No.', 'Customer', 'Phone', 'Number', 'Owes'],
      rightAligned: const {4},
      rows: [
        for (var i = 0; i < rows.length; i++)
          [
            '${i + 1}',
            rows[i].name,
            rows[i].phone ?? '',
            rows[i].numberLabel,
            formatMoney(_owes(rows[i])),
          ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final visible = _loading ? const <PosCustomer>[] : _visible;
    final owedTotal = visible.fold<int>(
      0,
      (s, c) => s + (_owes(c) > 0 ? _owes(c) : 0),
    );
    final owingCount = _customers.where((c) => _owes(c) > 0).length;
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: widget.owesOnly ? 'Credit' : 'Customers',
        showBack: false,
        actions: [
          TopBarPill(
            key: const ValueKey('customers_new'),
            icon: CupertinoIcons.add,
            label: 'New customer',
            onTap: _newCustomer,
          ),
          MoreMenu(
            items: [
              MoreMenuItem(
                label: 'Print list',
                onTap: () => printDocument(
                  context,
                  _printList,
                  printFileName(widget.owesOnly ? 'Credit' : 'Customers', ''),
                ),
              ),
              MoreMenuItem(label: 'Refresh', onTap: _load),
            ],
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
          children: [
            LayoutBuilder(
              builder: (context, c) {
                final search = SearchBox(
                  controller: _search,
                  hint: 'Search by number, name or phone',
                  onChanged: (_) => setState(() {}),
                  onClear: () => setState(_search.clear),
                );
                final pills = AppPillBar(
                  key: const ValueKey('customers_pills'),
                  items: [
                    AppPillItem('All', count: _customers.length),
                    AppPillItem('Owes money', count: owingCount),
                  ],
                  selectedIndex: _pill,
                  onSelect: (i) => setState(() => _pill = i),
                );
                if (c.maxWidth < 640) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [search, const SizedBox(height: 10), pills],
                  );
                }
                return Row(
                  children: [
                    SizedBox(width: 340, child: search),
                    const SizedBox(width: 14),
                    Expanded(child: pills),
                  ],
                );
              },
            ),
            const SizedBox(height: 10),
            Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text:
                        '${visible.length} customer'
                        '${visible.length == 1 ? '' : 's'}',
                  ),
                  const TextSpan(text: '   ·   Owed to you  '),
                  TextSpan(
                    text: formatMoney(owedTotal),
                    style: TextStyle(
                      color: owedTotal > 0
                          ? AppDesign.amountRed
                          : AppDesign.textMuted,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              key: const ValueKey('customers_summary'),
              style: TextStyle(color: AppDesign.textMuted, fontSize: 13),
            ),
            const SizedBox(height: 12),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(40),
                child: Center(child: CupertinoActivityIndicator()),
              )
            else if (_error != null)
              Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppDesign.danger),
                ),
              )
            else
              _table(visible),
          ],
        ),
      ),
    );
  }

  Widget _avatar(PosCustomer c) => Container(
    width: 32,
    height: 32,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: AppDesign.accent.withValues(alpha: 0.12),
      shape: BoxShape.circle,
    ),
    child: Text(
      c.name.trim().isEmpty ? '?' : c.name.trim()[0].toUpperCase(),
      style: TextStyle(
        color: AppDesign.accent,
        fontSize: 13,
        fontWeight: FontWeight.w700,
      ),
    ),
  );

  Widget _owesText(PosCustomer c) {
    final owes = _owes(c);
    if (c.id == 'walk-in') {
      return Text(
        '—',
        textAlign: TextAlign.right,
        style: TextStyle(
          color: AppDesign.textMuted,
          fontSize: 13,
          fontWeight: FontWeight.w500,
        ),
      );
    }
    return Text(
      formatMoney(owes > 0 ? owes : 0),
      textAlign: TextAlign.right,
      style: TextStyle(
        color: owes > 0 ? AppDesign.amountRed : AppDesign.textMuted,
        fontSize: 13,
        fontWeight: owes > 0 ? FontWeight.w700 : FontWeight.w500,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
  }

  Widget _numberText(PosCustomer c) => Text(
    c.numberLabel,
    style: TextStyle(
      color: AppDesign.blue,
      fontSize: 13,
      fontWeight: FontWeight.w600,
    ),
  );

  Widget _table(List<PosCustomer> rows) {
    return LinesTable(
      key: const ValueKey('customers_table'),
      columns: const [
        LinesTableColumn('Customer', flex: 4),
        LinesTableColumn('Number', width: 90),
        LinesTableColumn('Owes', width: 140, align: TextAlign.right),
        LinesTableColumn('Date added', width: 110, align: TextAlign.right),
      ],
      rowCount: rows.length,
      emptyText: _pill == 1 ? 'Nobody owes money' : 'No customers yet',
      cells: (i) {
        final c = rows[i];
        return [
          InkWell(
            key: ValueKey('customer_row_${c.id}'),
            onTap: () => _open(c),
            child: Row(
              children: [
                _avatar(c),
                const SizedBox(width: 10),
                Expanded(
                  child: LineItemCell(
                    c.name,
                    sub: _customerSub(c),
                  ),
                ),
              ],
            ),
          ),
          _numberText(c),
          _owesText(c),
          Text(
            c.id == 'walk-in' ? '—' : _date(c.createdAt),
            textAlign: TextAlign.right,
            style: TextStyle(color: AppDesign.textMuted, fontSize: 12),
          ),
        ];
      },
      phoneRow: (i) {
        final c = rows[i];
        return InkWell(
          key: ValueKey('customer_row_${c.id}'),
          onTap: () => _open(c),
          child: Row(
            children: [
              _avatar(c),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      c.name,
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Wrap(
                      spacing: 8,
                      children: [
                        _numberText(c),
                        if (_customerSub(c).isNotEmpty)
                          Text(
                            _customerSub(c),
                            style: TextStyle(
                              color: AppDesign.textMuted,
                              fontSize: 12,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              _owesText(c),
            ],
          ),
        );
      },
    );
  }
}
