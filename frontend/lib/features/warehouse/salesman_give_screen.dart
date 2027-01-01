import 'package:material_ui/material_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/salesman.dart';

import '../../core/feedback/feedback.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';

/// The warehouse list of one Salesman sale. No price on it.
Future<pw.Document> buildSalesmanGivePrint(
  SalesmanSale sale, {
  PrintHeader? header,
}) => buildPrintDocument(
  title: 'Warehouse list',
  documentNumber: sale.numberLabel,
  header: header,
  meta: [MapEntry('Date', formatPrintDate(sale.createdAt))],
  parties: [PrintParty('Customer', sale.customerName)],
  sections: [
    PrintSection(
      table: PrintTableData(
        headers: const ['Item', 'Qty'],
        rightAligned: const {1},
        rows: [
          [sale.itemName, formatQty(sale.quantityMilliunits, sale.unit)],
        ],
      ),
    ),
  ],
  generatedAt: DateTime.now(),
);

/// Warehouse: a released Salesman sale, given all at once.
class SalesmanGiveScreen extends StatelessWidget {
  final SalesmanRepository repository;
  final SalesmanSale sale;
  final String userId;
  final bool canGive;

  const SalesmanGiveScreen({
    super.key,
    required this.repository,
    required this.sale,
    required this.userId,
    required this.canGive,
  });

  String get _qty => formatQty(sale.quantityMilliunits, sale.unit);

  Future<void> _give(BuildContext context) async {
    final navigator = Navigator.of(context);
    final ok = await confirmAction(
      context,
      title: 'Give $_qty?',
      message: '${sale.itemName} to ${sale.customerName}.',
      confirmLabel: 'Give',
    );
    if (!ok || !context.mounted) return;
    final done = await runAction<bool>(
      context,
      action: () async {
        await repository.give(sale.id, userId: userId);
        return true;
      },
      successTitle: 'Given',
      successDetail: (_) => '${sale.itemName} $_qty',
      failTitle: 'Not given',
    );
    if (done == true) navigator.pop(true);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: AppDesign.screenBg,
    appBar: AppTopBar(
      title: '${sale.numberLabel} · ${sale.customerName}',
      actions: [
        MoreMenu(
          items: [
            MoreMenuItem(
              label: 'Print list',
              onTap: () => printDocument(
                context,
                () async => buildSalesmanGivePrint(
                  sale,
                  header: await loadPrintHeader(),
                ),
                printFileName('WarehouseList', sale.numberLabel),
              ),
            ),
          ],
        ),
      ],
    ),
    body: ListView(
      padding: const EdgeInsets.fromLTRB(14, 16, 14, 28),
      children: [
        KitCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SummaryRow('Customer', sale.customerName),
              SummaryRow('Sale', sale.numberLabel),
              SummaryRow(sale.itemName, _qty, bold: true),
            ],
          ),
        ),
        const SizedBox(height: 14),
        BusyButton(
          key: const ValueKey('salesman_give'),
          label: 'Give $_qty',
          big: true,
          onPressed: canGive ? () => _give(context) : null,
        ),
      ],
    ),
  );
}
