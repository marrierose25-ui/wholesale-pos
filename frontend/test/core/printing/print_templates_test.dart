import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/printing/print_document.dart';
import 'package:wholesale_pos_app/core/printing/templates/bulk_order_print.dart';
import 'package:wholesale_pos_app/core/printing/templates/credit_statement_print.dart';
import 'package:wholesale_pos_app/core/printing/templates/pickup_slip_print.dart';
import 'package:wholesale_pos_app/core/printing/templates/purchase_print.dart';
import 'package:wholesale_pos_app/core/printing/templates/sale_receipt_print.dart';
import 'package:wholesale_pos_app/core/printing/templates/monthly_report_print.dart';

const _amharicShop = 'አበበ ሼጎ';
const _amharicCustomer = 'ጸሐይ ወርቅ';
const _amharicProduct = 'ሽንኩርት';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final date = DateTime(2026, 12, 10, 9, 30);
  final header = PrintHeader(
    name: _amharicShop,
    phone: '+251911000111',
    address: 'አዲስ አበባ',
    tin: '0012345',
    footerNote: 'እናመሰግናለን',
  );

  test('bulk order print builds with Amharic names and 120 rows (3+ pages)',
      () async {
    final lines = [
      for (var i = 0; i < 120; i++)
        BulkOrderLine(
          id: 'line-$i',
          orderId: 'bo-1',
          lineNo: i + 1,
          productId: 'p-$i',
          productNameSnapshot: '$_amharicProduct $i',
          unitFactorMilliunits: 1000,
          quantityMilliunits: 2000,
          listPriceMinorUnits: 12000,
          unitPriceMinorUnits: 10000,
          workersPriceMinorUnits: 500,
          unitCostMm: 7000,
          createdAt: date,
          updatedAt: date,
        ),
    ];
    final order = BulkOrder(
      id: 'bo-123456',
      orderNo: 12,
      customerId: 'c-1',
      storeId: 's-1',
      createdBy: 'u-1',
      createdAt: date,
      updatedAt: date,
      customerName: _amharicCustomer,
      lines: lines,
    );
    final model = BulkOrderPrintModel.fromOrder(
      order,
      customerPhone: '+251911000999',
      customerNumber: 'C-0001',
    );

    // The input model has no list price, discount or cost: only final prices.
    expect(model.lines, hasLength(120));
    expect(model.lines.first.unitPrice, MoneyUtils.formatBr(10000));
    expect(model.lines.first.unitPrice,
        isNot(MoneyUtils.formatBr(12000)));
    expect(model.lines.first.total, MoneyUtils.formatBr(20000));

    final doc = await buildBulkOrderPrint(
      model: model,
      header: header,
      generatedAt: date,
    );
    final bytes = await doc.save();
    expect(doc.document.pdfPageList.pages.length, greaterThan(1));
    expect(bytes, isNotEmpty);
  });

  test('faktur print puts the quantity in the Qty column, lines numbered',
      () async {
    BulkOrderLine line(int no, String name, String? unit, int qty, int cancelled) =>
        BulkOrderLine(
          id: 'l$no',
          orderId: 'bo-1',
          lineNo: no,
          productId: 'p-$no',
          productNameSnapshot: name,
          unitLabel: unit,
          unitFactorMilliunits: 1000,
          quantityMilliunits: qty,
          cancelledMilliunits: cancelled,
          listPriceMinorUnits: 835000,
          unitPriceMinorUnits: 835000,
          workersPriceMinorUnits: 0,
          createdAt: date,
          updatedAt: date,
        );
    final model = BulkOrderPrintModel.fromOrder(
      BulkOrder(
        id: 'bo-1',
        orderNo: 1,
        customerId: 'c-1',
        storeId: 's-1',
        createdBy: 'u-1',
        createdAt: date,
        updatedAt: date,
        customerName: 'semir',
        lines: [
          line(1, 'sugar', 'kuntal', 200000, 0),
          line(2, 'gone', 'kuntal', 1000, 1000),
          line(3, _amharicProduct, null, 330000, 0),
        ],
      ),
    );
    expect(model.rows, [
      ['1', 'sugar', '200 kuntal', '8,350.00 Br', '1,670,000.00 Br'],
      ['2', _amharicProduct, '330', '8,350.00 Br', '2,755,500.00 Br'],
    ]);
    final doc = await buildBulkOrderPrint(
      model: model,
      header: header,
      generatedAt: date,
    );
    expect(await doc.save(), isNotEmpty);
  });

  test('faktur print shows Previous balance when an older faktur is owed',
      () {
    BulkOrder order(String id, int no, DateTime at, int qty) => BulkOrder(
          id: id,
          orderNo: no,
          customerId: 'c-1',
          storeId: 's-1',
          createdBy: 'u-1',
          createdAt: at,
          updatedAt: at,
          customerName: _amharicCustomer,
          lines: [
            BulkOrderLine(
              id: '$id-l1',
              orderId: id,
              lineNo: 1,
              productId: 'p-1',
              productNameSnapshot: _amharicProduct,
              unitFactorMilliunits: 1000,
              quantityMilliunits: qty,
              listPriceMinorUnits: 5000,
              unitPriceMinorUnits: 5000,
              workersPriceMinorUnits: 0,
              unitCostMm: 300000,
              createdAt: at,
              updatedAt: at,
            ),
          ],
        );
    final older = order('bo-11', 11, DateTime(2026, 12, 9, 9, 0), 2000);
    final currentBase = order('bo-12', 12, date, 1000);
    final current = BulkOrder(
      id: currentBase.id,
      orderNo: currentBase.orderNo,
      customerId: currentBase.customerId,
      storeId: currentBase.storeId,
      createdBy: currentBase.createdBy,
      createdAt: currentBase.createdAt,
      updatedAt: currentBase.updatedAt,
      customerName: currentBase.customerName,
      lines: currentBase.lines,
      payments: [
        BulkOrderPayment(
          id: 'pay-1',
          orderId: currentBase.id,
          kind: 'PAYMENT',
          method: 'CASH',
          amountMinorUnits: 3000,
          itemsPartMinorUnits: 3000,
          workersPartMinorUnits: 0,
          createdBy: 'u-1',
          createdAt: date,
        ),
      ],
    );
    final model = BulkOrderPrintModel.fromOrder(
      current,
      customerOrders: [older, current],
    );
    expect(model.previousBalance, 10000);
    expect(model.previousLabels, 'F-00011');
    expect(model.grandTotal, MoneyUtils.formatBr(15000));
    final totals = {for (final e in model.totals) e.key: e.value};
    expect(totals.keys.any((k) => k.startsWith('Previous balance')), isTrue);
    final paidKey = totals.keys.firstWhere((k) => k.startsWith('Paid'));
    expect(paidKey, contains('cash'));
    expect(totals[paidKey], MoneyUtils.formatBr(3000));
    expect(model.remaining, MoneyUtils.formatBr(15000 - 3000));
  });

  test('sale receipt print builds with Amharic names and 120 rows', () async {
    final items = [
      for (var i = 0; i < 120; i++)
        SaleItem(
          id: 'si-$i',
          saleId: 'sale-1',
          productId: 'p-$i',
          productNameSnapshot: '$_amharicProduct $i',
          unitPriceSnapshotMinorUnits: 10000,
          quantityText: '2',
          billingQuantityMilliunits: 2000,
          lineTotalMinorUnits: 20000,
        ),
    ];
    final sale = Sale(
      id: 'sale-1',
      receiptNumber: 'R-0001',
      cashierId: 'u-1',
      deviceId: 'd-1',
      shiftId: 'sh-1',
      customerName: _amharicCustomer,
      paymentMethod: 'LOAN',
      subtotalMinorUnits: 2400000,
      discountMinorUnits: 0,
      totalMinorUnits: 2400000,
      amountPaidMinorUnits: 0,
      changeMinorUnits: 0,
      status: 'COMPLETED',
      createdAt: date,
      items: items,
      payments: const [],
    );
    final model = SaleReceiptModel.fromSale(
      sale,
      creditBalanceMinorUnits: 2400000,
    );
    expect(model.lines, hasLength(120));
    final doc = await buildSaleReceiptPrint(
      model: model,
      header: header,
      generatedAt: date,
    );
    expect(doc.document.pdfPageList.pages.length, greaterThan(1));
  });

  test('pickup slip print builds with Amharic names and 120 rows', () async {
    final model = PickupSlipModel(
      receiptNumber: 'R-0002',
      customerName: _amharicCustomer,
      date: date,
      collected: [
        for (var i = 0; i < 120; i++)
          PickupSlipLine(item: '$_amharicProduct $i', qty: '2'),
      ],
      waiting: const [PickupSlipLine(item: _amharicProduct, qty: '1')],
    );
    final doc = await buildPickupSlipPrint(
      model: model,
      header: header,
      generatedAt: date,
    );
    expect(doc.document.pdfPageList.pages.length, greaterThan(1));
  });

  test('purchase print builds with Amharic names and 120 rows', () async {
    final purchase = DirectPurchase(
      id: 'dp-123456',
      storeId: 's-1',
      paymentMethod: 'CASH',
      status: 'POSTED',
      purchasedBy: 'u-1',
      purchasedAt: date,
      createdAt: date,
      lines: [
        for (var i = 0; i < 120; i++)
          DirectPurchaseLine(
            id: 'dpl-$i',
            purchaseId: 'dp-123456',
            lineNo: i + 1,
            productId: 'p-$i',
            productName: '$_amharicProduct $i',
            unit: 'piece',
            quantityMilliunits: 1000,
            unitCostMinorUnits: 5000,
          ),
      ],
    );
    final model = PurchasePrintModel.fromDirectPurchase(purchase);
    final doc = await buildPurchasePrint(
      model: model,
      header: header,
      generatedAt: date,
    );
    expect(doc.document.pdfPageList.pages.length, greaterThan(1));
  });

  test('credit statement print builds with Amharic names and 120 rows',
      () async {
    final customer = PosCustomer(
      id: 'c-1',
      name: _amharicCustomer,
      phone: '+251911000999',
      customerNo: 1,
      createdAt: date,
    );
    final credit = CustomerCredit(customer: customer, outstandingMinorUnits: 50000);
    final repayments = [
      for (var i = 0; i < 120; i++)
        CreditRepayment(
          id: 'r-$i',
          customerId: 'c-1',
          cashMinorUnits: 1000,
          bankMinorUnits: 0,
          createdBy: 'u-1',
          createdAt: date,
        ),
    ];
    final model = CreditStatementModel.fromCustomer(
      credit: credit,
      repayments: repayments,
    );
    final doc = await buildCreditStatementPrint(
      model: model,
      header: header,
      generatedAt: date,
    );
    expect(doc.document.pdfPageList.pages.length, greaterThan(1));
  });

  test('monthly report print builds with Amharic names and 120 rows (3+ pages)',
      () async {
    final model = MonthlyReportModel(
      month: DateTime(2026, 12, 1),
      generatedAt: date,
      summary: const MonthlyReportSummary(
        revenueMinor: 2400000,
        salesCount: 120,
        cashMinor: 1200000,
        bankMinor: 600000,
        creditMinor: 600000,
        grossProfitMinor: 900000,
        stockLossMinor: 10000,
        netProfitMinor: 890000,
        marginBasisPoints: 3750,
        purchasesTotalMinorUnits: 1500000,
        creditOutstandingMinorUnits: 50000,
        bulkOrdersCount: 2,
        bulkOrdersItemsTotalMinorUnits: 300000,
        bulkOrdersWorkersPaidMinorUnits: 20000,
        inventoryValueMinor: 700000,
      ),
      salesByDay: [
        for (var i = 0; i < 120; i++)
          MonthlySalesDayRow(
            date: '2026-12-${(i % 28 + 1).toString().padLeft(2, '0')}',
            sales: '${i + 1}',
            revenue: MoneyUtils.formatBr(20000),
            profit: MoneyUtils.formatBr(7500),
          ),
      ],
      topByRevenue: [
        for (var i = 0; i < 20; i++)
          MonthlyItemRow(
            item: '$_amharicProduct $i',
            qty: '2',
            revenue: MoneyUtils.formatBr(20000),
            profit: MoneyUtils.formatBr(7500),
          ),
      ],
      topByProfit: [
        for (var i = 0; i < 20; i++)
          MonthlyItemRow(
            item: '$_amharicProduct $i',
            qty: '2',
            revenue: MoneyUtils.formatBr(20000),
            profit: MoneyUtils.formatBr(7500),
          ),
      ],
      purchasesByItem: [
        for (var i = 0; i < 20; i++)
          MonthlyPurchaseRow(
            item: '$_amharicProduct $i',
            qty: '5',
            amount: MoneyUtils.formatBr(5000),
          ),
      ],
      inventoryAtMonthEnd: [
        for (var i = 0; i < 20; i++)
          MonthlyInventoryRow(
            item: '$_amharicProduct $i',
            qty: '10',
            avgCost: MoneyUtils.formatBr(5000),
            value: MoneyUtils.formatBr(50000),
          ),
      ],
      stockLosses: [
        for (var i = 0; i < 5; i++)
          MonthlyLossRow(
            item: '$_amharicProduct $i',
            qty: '1',
            loss: MoneyUtils.formatBr(1000),
          ),
      ],
      customersOwing: [
        for (var i = 0; i < 10; i++)
          MonthlyCustomerRow(
            customer: '$_amharicCustomer $i',
            number: 'C-${i + 1}',
            phone: '+251911000111',
            outstanding: MoneyUtils.formatBr(5000),
          ),
      ],
      bulkOrders: [
        for (var i = 0; i < 10; i++)
          MonthlyBulkOrderRow(
            number: 'BO-${i + 1}',
            customer: '$_amharicCustomer $i',
            itemsTotal: MoneyUtils.formatBr(50000),
            paid: MoneyUtils.formatBr(20000),
            balance: MoneyUtils.formatBr(30000),
          ),
      ],
      shifts: [
        for (var i = 0; i < 10; i++)
          MonthlyShiftRow(
            cashier: _amharicCustomer,
            opened: '01 Dec 2026 08:00',
            closed: '01 Dec 2026 18:00',
            expected: MoneyUtils.formatBr(15000),
            counted: MoneyUtils.formatBr(15000),
            difference: MoneyUtils.formatBr(0),
          ),
      ],
    );
    final doc = await buildMonthlyReportPrint(
      model: model,
      header: header,
      generatedAt: date,
    );
    final bytes = await doc.save();
    expect(doc.document.pdfPageList.pages.length, greaterThan(1));
    expect(bytes, isNotEmpty);
  });
}
