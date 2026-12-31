import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../core/auth/features.dart' show canSeeCosts;
import '../../core/shell/refresh.dart';
import '../../core/feedback/feedback.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../../core/utils/plural.dart';
import 'salesman_dialogs.dart';
import 'salesman_parts.dart';
import 'salesman_sale_screen.dart';

/// One load: what is left, its customers and its adjustments.
class SalesmanItemScreen extends StatefulWidget {
  final SalesmanRepository repository;
  final User currentUser;
  final SalesmanBook book;
  final String itemId;
  final VoidCallback? onDataChanged;

  const SalesmanItemScreen({
    super.key,
    required this.repository,
    required this.currentUser,
    required this.book,
    required this.itemId,
    this.onDataChanged,
  });

  @override
  State<SalesmanItemScreen> createState() => _SalesmanItemScreenState();
}

class _SalesmanItemScreenState extends State<SalesmanItemScreen> {
  late SalesmanBook _book = widget.book;

  bool get _sells => widget.currentUser.mayDo('salesman_sell');
  bool get _items => widget.currentUser.mayDo('salesman_items');
  bool get _seesCost =>
      widget.currentUser.role == 'OWNER' ||
      (canSeeCosts(widget.currentUser) && _items);
  SalesmanItem get _item => _book.item(widget.itemId);

  Future<void> _reload() async {
    try {
      final book = await widget.repository.book(userId: widget.currentUser.id);
      if (mounted) setState(() => _book = book);
    } catch (e) {
      if (mounted) {
        await showResult(
          context,
          ok: false,
          title: 'Not refreshed',
          detail: friendlyError(e),
        );
      }
    }
  }

  Future<void> _after(Future<bool> dialog) async {
    if (!await dialog) return;
    widget.onDataChanged?.call();
    if (mounted) await _reload();
  }

  Future<void> _addCustomer() => _after(
    showSalesmanSaleDialog(
      context,
      repository: widget.repository,
      book: _book,
      userId: widget.currentUser.id,
      item: _item,
    ),
  );

  Future<void> _adjust() => _after(
    showSalesmanAdjustDialog(
      context,
      repository: widget.repository,
      item: _item,
      leftMilliunits: _book.leftOf(_item),
      userId: widget.currentUser.id,
    ),
  );

  Future<void> _edit() => _after(
    showSalesmanItemDialog(
      context,
      repository: widget.repository,
      book: _book,
      userId: widget.currentUser.id,
      item: _item,
    ),
  );

  Future<void> _open(SalesmanSale sale) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => SalesmanSaleScreen(
          repository: widget.repository,
          currentUser: widget.currentUser,
          book: _book,
          saleId: sale.id,
          onDataChanged: widget.onDataChanged,
        ),
      ),
    );
    if (mounted) await _reload();
  }

  @override
  Widget build(BuildContext context) {
    final phone = MediaQuery.sizeOf(context).width < 600;
    final item = _item;
    final totals = _book.totalsOf(item);
    final left = totals.leftMilliunits;
    final cost = _book.costs[item.id];
    final sales = _book.salesOf(item.id);
    final adjustments = _book.adjustmentsOf(item.id);
    final add = BusyButton(
      key: const ValueKey('salesman_add_customer'),
      label: 'Add customer',
      icon: CupertinoIcons.add,
      onPressed: _addCustomer,
    );
    final adjust = BusyButton(
      label: 'Adjustment',
      style: BusyButtonStyle.outline,
      onPressed: _adjust,
    );
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: item.name,
        chips: [salesmanItemChip(totals)],
        actions: [
          if (!phone && _items) adjust,
          if (!phone && _sells) add,
          RefreshButton(onRefresh: _reload),
          MoreMenu(
            tooltip: 'Item options',
            items: [
              if (_items) MoreMenuItem(label: 'Edit item', onTap: _edit),
            ],
          ),
        ],
      ),
      bottomNavigationBar: phone
          ? SalesmanBottomBar([if (_items) adjust, if (_sells) add])
          : null,
      body: RefreshIndicator(
        onRefresh: () => refreshNow(context, _reload),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.all(phone ? 12 : 20),
          children: [
            SalesmanTiles([
              KpiLetterTile(
                letter: 'L',
                label: 'Left',
                tone: StatusTone.green,
                value: formatQty(left, item.unit),
                caption:
                    'of ${formatQty(item.quantityMilliunits, '')} that came',
                valueColor: left < 0 ? AppDesign.amountRed : null,
              ),
              KpiLetterTile(
                letter: 'S',
                label: 'Sold',
                value: formatQty(totals.soldMilliunits, ''),
                caption: plural(totals.saleCount, 'sale'),
              ),
              KpiLetterTile(
                letter: 'B',
                label: 'Sales',
                value: formatMoney(totals.salesMinor),
                caption:
                    '${formatMoney(item.sellingPriceMinorUnits)} '
                    'per ${item.unit}',
              ),
              if (_seesCost)
                KpiLetterTile(
                  letter: 'P',
                  label: 'Profit',
                  tone: StatusTone.green,
                  value: moneyOrDash(totals.profitMinor),
                  caption: 'bought at ${moneyOrDash(cost)}',
                ),
            ]),
            const SizedBox(height: 20),
            const SalesmanHeading('Customers'),
            if (sales.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 40, horizontal: 24),
                child: Text(
                  'No customers yet. Tap Add customer to make the first sale.',
                  textAlign: TextAlign.center,
                ),
              )
            else
              KitCard(
                child: Column(
                  children: [
                    for (var i = 0; i < sales.length; i++) ...[
                      if (i > 0) const KitDivider(vertical: 0),
                      _saleRow(sales[i]),
                    ],
                  ],
                ),
              ),
            if (adjustments.isNotEmpty) ...[
              const SizedBox(height: 20),
              const SalesmanHeading('Adjustments'),
              KitCard(
                child: Column(
                  children: [
                    for (final a in adjustments)
                      SalesmanRow(
                        title: a.reason,
                        sub: formatAddisDateTime(a.createdAt),
                        value: signedQty(a.deltaMilliunits, item.unit),
                        valueColor: a.deltaMilliunits < 0
                            ? AppDesign.amountRed
                            : AppDesign.amountGreen,
                      ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _saleRow(SalesmanSale s) => InkWell(
    key: ValueKey('salesman_sale_${s.id}'),
    onTap: () => _open(s),
    child: SalesmanRow(
      title: s.customerName,
      sub:
          '${s.numberLabel} · ${formatDayShort(toAddisAbabaTime(s.createdAt))} · '
          '${formatQty(s.quantityMilliunits, s.unit)}',
      value: formatMoney(s.total),
      struck: s.isCancelled,
      chips: salesmanSaleChips(s),
    ),
  );
}
