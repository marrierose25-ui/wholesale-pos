import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/printing/print_document.dart';
import 'package:wholesale_pos_app/core/printing/templates/bulk_order_print.dart';
import 'package:wholesale_pos_app/core/printing/templates/pickup_slip_print.dart';
import 'package:wholesale_pos_app/core/printing/templates/purchase_print.dart';
import 'package:wholesale_pos_app/core/printing/templates/sale_receipt_print.dart';
import 'package:wholesale_pos_app/core/printing/templates/workers_pay_print.dart';
import 'package:wholesale_pos_app/core/printing/templates/monthly_report_print.dart';

const _amharicShop = 'አበበ ሼጎ';
const _amharicCustomer = 'ጸሐይ ወርቅ';
const _amharicProduct = 'ሽንኩርት';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final date = DateTime(2026, 12, 10, 9, 30);
  final header = PrintHeader(
    name: _amharicShop,
    footerNote: 'እናመሰግናለን',
  );

  test("workers' pay print lists items, customers and the total to pay", () async {
    WorkersPayEntry entry(String kind, int amount, {String? customer}) =>
        WorkersPayEntry(
          id: '$kind$customer$amount',
          kind: kind,
          amountMinorUnits: amount,
          createdBy: 'o',
          createdAt: DateTime(2026, 12, 25, 9),
          item: 'ስኳር',
          quantityMilliunits: 2500,
          unit: 'kuntal',
          rateMinorUnits: 3000,
          description: 'F-00001',
          customerId: customer,
          customerName: customer,
        );
    final fakturs = [
      entry('BULK_LOAD', 7500, customer: 'አይመን'),
      entry('BULK_RETURN', -3000, customer: 'አይመን'),
      entry('BULK_LOAD', 6000, customer: 'Kedir'),
    ];
    final all = WorkersPayPrintModel(
      purchases: [entry('PURCHASE', 7500)],
      fakturs: fakturs,
      paid: [entry('PAYOUT', -5000)],
      totals: const {'To pay': 13000},
    );
    final tables = [for (final s in all.sections) s.table];
    expect(tables[0]!.rows.single.sublist(2), ['ስኳር', '2.5 kuntal', '30 Br', '75 Br']);
    expect(tables[1]!.rows, [['አይመን', '45 Br'], ['Kedir', '60 Br']]);
    expect(tables[1]!.totalsRow, ['Total', '105 Br']);
    expect(tables[2]!.totalsRow, ['Total', '-50 Br']);
    expect(all.sections.last.totals!.single.value, '130 Br');
    final person = WorkersPayPrintModel(
      fakturs: fakturs.take(2).toList(),
      person: 'አይመን',
    );
    expect(person.sections.single.table!.rows, hasLength(2));
    expect(person.sections.single.table!.totalsRow!.last, '45 Br');
    for (final model in [all, person]) {
      final doc = await buildWorkersPayPrint(model: model);
      expect(await doc.save(), isNotEmpty);
    }
  });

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
      ['1', 'sugar', '200 kuntal', '8,350 Br', '1,670,000 Br'],
      ['2', _amharicProduct, '330', '8,350 Br', '2,755,500 Br'],
    ]);
    final doc = await buildBulkOrderPrint(
      model: model,
      header: header,
      generatedAt: date,
    );
    expect(await doc.save(), isNotEmpty);
  });

  test('faktur print has a ቀሪ እቃ column only while goods wait', () async {
    BulkOrderLine line(int no, int qty) => BulkOrderLine(
      id: 'l$no',
      orderId: 'bo-1',
      lineNo: no,
      productId: 'p-$no',
      productNameSnapshot: 'sukar',
      unitLabel: 'kuntal',
      unitFactorMilliunits: 1000,
      quantityMilliunits: qty,
      listPriceMinorUnits: 1800000,
      unitPriceMinorUnits: 1800000,
      workersPriceMinorUnits: 0,
      createdAt: date,
      updatedAt: date,
    );
    BulkOrderTake take(int no, String kind, int qty) => BulkOrderTake(
      id: 't$no-$kind',
      orderId: 'bo-1',
      lineId: 'l$no',
      kind: kind,
      quantityMilliunits: qty,
      createdBy: 'u-1',
      createdAt: date,
    );
    BulkOrderPrintModel model(List<BulkOrderTake> takes) =>
        BulkOrderPrintModel.fromOrder(
          BulkOrder(
            id: 'bo-1',
            orderNo: 1,
            customerId: 'c-1',
            storeId: 's-1',
            createdBy: 'u-1',
            createdAt: date,
            updatedAt: date,
            customerName: 'aschalew',
            frontBalance: 2500000,
            lines: [line(1, 5000), line(2, 2000), line(3, 1000)],
            takes: takes,
          ),
        );

    // 3 of 5 taken and the rest sent on; 1.25 of 2; the last one all given.
    final waiting = model([
      take(1, 'TAKE', 3000),
      take(1, 'LATER', 2000),
      take(2, 'TAKE', 1250),
      take(2, 'LATER', 750),
      take(3, 'TAKE', 1000),
    ]);
    expect(waiting.headers, [
      'No.',
      'Item',
      'ቀሪ እቃ',
      'Qty',
      'Unit price',
      'Total',
    ]);
    expect(waiting.rows.map((r) => r[2]), ['2', '0.75', '']);
    expect(waiting.rows.first[3], '5 kuntal');
    final doc = await buildBulkOrderPrint(
      model: waiting,
      header: header,
      generatedAt: date,
    );
    final bytes = await doc.save();
    expect(bytes, isNotEmpty);

    // Not given yet is not ቀሪ እቃ: nothing was sent there.
    final open = model([take(1, 'TAKE', 3000)]);
    expect(open.headers, isNot(contains('ቀሪ እቃ')));
    expect(open.rows.first, hasLength(5));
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
      frontBalance: 3000,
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
    final model = BulkOrderPrintModel.fromOrder(current);
    expect(model.frontBalance, 3000);
    expect(model.grandTotal, MoneyUtils.formatBr(8000));
    final totals = {for (final e in model.totals) e.key: e.value};
    // These lines in this order, no "Items total".
    expect(totals.keys, [
      "Workers' price",
      'የፊት ቀሪ',
      'Total (Br)',
      'Paid',
      'Remaining',
    ]);
    expect(totals['Paid'], MoneyUtils.formatBr(3000));
    expect(model.remaining, MoneyUtils.formatBr(5000));
    // Nothing paid: no Paid line; a zero workers' price still prints.
    final unpaid = BulkOrderPrintModel.fromOrder(currentBase);
    expect(unpaid.totals.map((e) => e.key), isNot(contains('Paid')));
    expect(unpaid.totals.first.value, MoneyUtils.formatBr(0));
  });

  test('a free receipt names the reason and no payment', () {
    final sale = Sale(
      id: 'g',
      receiptNumber: 'R-2',
      cashierId: 'u-1',
      deviceId: 'd-1',
      shiftId: 'sh-1',
      customerId: 'giveaway',
      customerName: 'Home/Giveaway',
      paymentMethod: 'CASH',
      subtotalMinorUnits: 0,
      discountMinorUnits: 0,
      totalMinorUnits: 0,
      amountPaidMinorUnits: 0,
      changeMinorUnits: 0,
      createdAt: date,
      items: [
        SaleItem(
          id: 'g1',
          saleId: 'g',
          productId: 'zeyt',
          productNameSnapshot: 'zeyt',
          unitPriceSnapshotMinorUnits: 0,
          quantityText: '3 carton',
          billingQuantityMilliunits: 3000,
          lineTotalMinorUnits: 0,
          notes: 'home',
        ),
      ],
    );
    final model = SaleReceiptModel.fromSale(sale);
    expect(model.isGiveaway, isTrue);
    expect(model.freeReason, 'home');
  });

  test('a giveaway with money on top prints the money, its bank and the reason', () {
    final sale = Sale(
      id: 'g',
      receiptNumber: 'R-2',
      cashierId: 'u-1',
      deviceId: 'd-1',
      shiftId: 'sh-1',
      customerId: 'giveaway',
      customerName: 'Home/Giveaway',
      paymentMethod: 'BANK',
      subtotalMinorUnits: 9000,
      discountMinorUnits: 0,
      totalMinorUnits: 9000,
      amountPaidMinorUnits: 9000,
      changeMinorUnits: 0,
      createdAt: date,
      items: [
        SaleItem(
          id: 'g1',
          saleId: 'g',
          productId: 'zeyt',
          productNameSnapshot: 'zeyt',
          unitPriceSnapshotMinorUnits: 3000,
          quantityText: '3 carton',
          billingQuantityMilliunits: 3000,
          lineTotalMinorUnits: 9000,
          notes: 'home',
        ),
      ],
      payments: [
        SalePayment(
          id: 'p',
          saleId: 'g',
          method: 'BANK',
          amountMinorUnits: 9000,
          bankName: 'CBE',
          createdAt: date,
        ),
      ],
    );
    final model = SaleReceiptModel.fromSale(sale);
    expect(model.isGiveaway, isTrue);
    expect(model.isPaidGiveaway, isTrue);
    expect(model.freeReason, 'home');
    expect(model.bankName, 'CBE');
    expect(model.tenders['BANK'], '90 Br');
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
    );
    expect(model.lines, hasLength(120));
    final doc = await buildSaleReceiptPrint(
      model: model,
      header: header,
      generatedAt: date,
    );
    expect(doc.document.pdfPageList.pages.length, greaterThan(1));
  });

  test('the receipt lists what is still to be collected', () async {
    SaleItem item(String id, String name, int cartons) => SaleItem(
      id: id,
      saleId: 's',
      productId: id,
      productNameSnapshot: name,
      unitPriceSnapshotMinorUnits: 1000,
      quantityText: '$cartons carton',
      billingQuantityMilliunits: cartons * 1000,
      unitFactorMilliunits: 12000,
      lineTotalMinorUnits: cartons * 1000,
    );
    final sale = Sale(
      id: 's',
      receiptNumber: 'R-1',
      cashierId: 'u-1',
      deviceId: 'd-1',
      shiftId: 'sh-1',
      paymentMethod: 'CASH',
      collectLater: true,
      subtotalMinorUnits: 15000,
      discountMinorUnits: 0,
      totalMinorUnits: 15000,
      amountPaidMinorUnits: 15000,
      changeMinorUnits: 0,
      createdAt: date,
      items: [item('a', 'Pasta 500g', 10), item('b', 'Zeyt', 5)],
    );
    PickupHistoryRow row(String line, String kind, int cartons) =>
        PickupHistoryRow(
          id: '$line$kind',
          saleItemId: line,
          kind: kind,
          quantityMilliunits: cartons * 12000,
          refundMinorUnits: 0,
          createdBy: 'u-1',
          createdAt: date,
        );
    final left = saleRowsStillToCollect(sale, [
      row('a', 'PICKUP', 6),
      row('b', 'PICKUP', 3),
      row('b', 'CANCEL', 2),
    ]);
    expect(left, [(item: 'Pasta 500g', qty: '4 carton')]);
    expect(
      saleRowsStillToCollect(sale, [row('a', 'PICKUP', 10), row('b', 'PICKUP', 5)]),
      isEmpty,
    );
    final doc = await buildSaleReceiptPrint(
      model: SaleReceiptModel.fromSale(sale, collectLater: left),
      header: header,
      generatedAt: date,
    );
    expect(doc.document.pdfPageList.pages, hasLength(1));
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
