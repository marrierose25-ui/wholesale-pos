import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../print_document.dart';

class CreditStatementLine {
  final String date;
  final String description;
  final String amount;

  const CreditStatementLine({
    required this.date,
    required this.description,
    required this.amount,
  });
}

class CreditStatementModel {
  final String customerName;
  final String customerNumber;
  final String? phone;
  final List<CreditStatementLine> salesOnCredit;
  final List<CreditStatementLine> repayments;
  final List<CreditStatementLine> openBulkOrders;
  final String balance;

  const CreditStatementModel({
    required this.customerName,
    required this.customerNumber,
    this.phone,
    required this.salesOnCredit,
    required this.repayments,
    required this.openBulkOrders,
    required this.balance,
  });

  factory CreditStatementModel.fromCustomer({
    required CustomerCredit credit,
    required List<CreditRepayment> repayments,
    List<BulkOrder> bulkOrders = const [],
    List<Sale> creditSales = const [],
  }) {
    return CreditStatementModel(
      customerName: credit.customer.name,
      customerNumber: credit.customer.numberLabel,
      phone: credit.customer.phone,
      salesOnCredit: [
        for (final sale in creditSales)
          CreditStatementLine(
            date: formatPrintDate(sale.createdAt),
            description: 'Sale ${sale.receiptNumber}',
            amount: MoneyUtils.formatBr(sale.totalMinorUnits),
          ),
      ],
      repayments: [
        for (final repayment in repayments)
          CreditStatementLine(
            date: formatPrintDate(repayment.createdAt),
            description: [
              if (repayment.cashMinorUnits > 0) 'Cash',
              if (repayment.bankMinorUnits > 0) 'Bank',
            ].join(' / '),
            amount: MoneyUtils.formatBr(
              repayment.cashMinorUnits + repayment.bankMinorUnits,
            ),
          ),
      ],
      openBulkOrders: [
        for (final order in bulkOrders)
          if (order.isOpen && !order.isChecked)
            CreditStatementLine(
              date: formatPrintDate(order.createdAt),
              description: 'Bulk order ${order.numberLabel}',
              amount: MoneyUtils.formatBr(order.balance),
            ),
      ],
      balance: MoneyUtils.formatBr(credit.outstandingMinorUnits),
    );
  }
}

Future<pw.Document> buildCreditStatementPrint({
  required CreditStatementModel model,
  PrintHeader? header,
  DateTime? generatedAt,
}) {
  PrintTableData table(List<CreditStatementLine> lines) => PrintTableData(
    headers: const ['Date', 'Description', 'Amount'],
    rightAligned: const {2},
    rows: [
      for (final line in lines) [line.date, line.description, line.amount],
    ],
  );
  return buildPrintDocument(
    title: 'Credit statement',
    documentNumber: model.customerNumber,
    header: header,
    meta: [MapEntry('Date', formatPrintDate(generatedAt ?? DateTime.now()))],
    parties: [
      PrintParty('Customer', model.customerName),
      if ((model.phone ?? '').trim().isNotEmpty)
        PrintParty('Phone', model.phone!.trim()),
    ],
    sections: [
      PrintSection(heading: 'Sales on credit', table: table(model.salesOnCredit)),
      PrintSection(heading: 'Repayments', table: table(model.repayments)),
      PrintSection(heading: 'Open bulk orders', table: table(model.openBulkOrders)),
      PrintSection(
        totals: [MapEntry('BALANCE', model.balance)],
        boldTotals: const {'BALANCE'},
      ),
    ],
    generatedAt: generatedAt ?? DateTime.now(),
  );
}
