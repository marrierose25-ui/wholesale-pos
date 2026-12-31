import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../core/shell/refresh.dart';
import '../../core/feedback/feedback.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/print_table.dart';
import 'package:pdf/widgets.dart' as pw;

import '../../core/shell/refreshable_tab.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/plural.dart';
import 'customer_editor.dart';

/// Customers: the POS customer directory. Every
/// sale is booked against a record from this list, so names and phones are
/// kept here once. Balances come from [CreditRepository], so this list and
/// the customer credit page can never disagree. Tap a row → the customer's
/// credit page.
class CustomersScreen extends StatefulWidget {
  final CreditRepository creditRepository;
  final User currentUser;
  final VoidCallback? onDataChanged;


  const CustomersScreen({
    super.key,
    required this.creditRepository,
    required this.currentUser,
    this.onDataChanged,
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
  bool _loading = true;
  String? _error;
  final TextEditingController _search = TextEditingController();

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
      final customers = await widget.creditRepository.listCustomers();
      if (!mounted) return;
      setState(() {
        _customers = customers;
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

  List<PosCustomer> get _visible {
    final q = _search.text.trim().toLowerCase();
    final list = [
      for (final c in _customers)
        if (
            (q.isEmpty ||
                c.name.toLowerCase().contains(q) ||
                (c.phone ?? '').toLowerCase().contains(q) ||
                c.matchesNumberQuery(q)))
          c,
    ];
    list.sort((a, b) {
      // Berari (walk-in) first, Home/Giveaway second.
      int rank(String id) => id == 'walk-in' ? 0 : id == 'giveaway' ? 1 : 2;
      final byRank = rank(a.id).compareTo(rank(b.id));
      if (byRank != 0) return byRank;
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

  bool get _canSave => widget.currentUser.mayDo('customer_save');

  Future<void> _open(PosCustomer c) async {
    if (c.id == 'walk-in' || c.id == 'giveaway') return;
    final saved = await showCustomerEditor(context, credit: widget.creditRepository,
      existing: c, others: _customers,
      ownerId: widget.currentUser.mayDo('customer_delete') ? widget.currentUser.id : null);
    if (saved) {
      widget.onDataChanged?.call();
      await _load();
    }
  }

  Future<pw.Document> _printList() async {
    final rows = _visible;
    return buildTablePrint(title: 'Customers', header: await loadPrintHeader(),
      headers: const ['No.', 'Customer'],
      rows: [for (final c in rows) [c.numberLabel, c.name]]);
  }

  @override
  Widget build(BuildContext context) {
    final visible = _loading ? const <PosCustomer>[] : _visible;
    final mainButton = TopBarPill(
      key: const ValueKey('customers_new'),
      icon: CupertinoIcons.add,
      label: 'New customer',
      onTap: _newCustomer,
    );
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Customers',
        showBack: false,
        actions: [
          if (!isPhone(context) && _canSave) mainButton,
          RefreshButton(onRefresh: _load),
          MoreMenu(
            items: [
              MoreMenuItem(
                label: 'Print list',
                onTap: () => printDocument(
                  context,
                  _printList,
                  printFileName('Customers', ''),
                ),
              ),
            ],
          ),
        ],
      ),
      bottomNavigationBar: _canSave ? PhoneActionBar.of(context, [mainButton]) : null,
      body: RefreshIndicator(
        onRefresh: () => refreshNow(context, _load),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
          children: [
            SearchBox(controller: _search, hint: 'Search customer',
              onChanged: (_) => setState(() {}), onClear: () => setState(_search.clear)),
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
      c.name.trim().isEmpty ? '?' : c.name.trim().characters.first.toUpperCase(),
      style: TextStyle(
        color: AppDesign.accent,
        fontSize: 13,
        fontWeight: FontWeight.w700,
      ),
    ),
  );

  Widget _table(List<PosCustomer> rows) => LayoutBuilder(builder: (context, box) {
    final columns = box.maxWidth >= 900 ? 2 : 1;
    return KitCard(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [const Expanded(child: KitHeadCell('Customer')), Text(plural(rows.length, 'customer'))]),
      Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        for (var column = 0; column < columns; column++) ...[
          if (column > 0) const SizedBox(width: 28),
          Expanded(child: Column(children: [
            for (var i = column; i < rows.length; i += columns) _customerRow(rows[i]),
          ])),
        ],
      ]),
    ]));
  });

  Widget _customerRow(PosCustomer c) => InkWell(
    key: ValueKey('customer_row_${c.id}'),
    onTap: c.id == 'walk-in' || c.id == 'giveaway' || !_canSave
        ? null
        : () => _open(c),
    child: Container(padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AppDesign.hairline))),
      child: Row(children: [_avatar(c), const SizedBox(width: 10),
        Expanded(child: LineItemCell(c.name, sub: c.numberLabel)),
        if (c.id == 'walk-in' || c.id == 'giveaway')
          const StatusChip('Fixed', tone: StatusTone.grey),
      ])),
  );
}
