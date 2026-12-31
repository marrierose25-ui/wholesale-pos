/// The `pos-api` bodies that a device and the web must build the same way,
/// because a request holds them until somebody says yes.
library;

import 'package:pos_core/inventory.dart';
import 'package:pos_core/sales.dart';

extension SaleEditBody on SaleEdit {
  Map<String, Object?> toApiBody() => {
    'sale_id': saleId,
    'expected_revision': expectedRevision,
    'kind': kind,
    'note': ?note,
    'refund': ?refund?.toJson(),
    'lines': [
      for (final line in newLines)
        {
          'product_id': line.productId,
          'unit_index': line.unitIndex,
          'quantity_milliunits': line.quantityMilliunits,
          'unit_price_minor_units': line.unitPriceMinorUnits,
        },
    ],
    'payments': newPayments.banks.length > 1
        ? [
            {'method': 'CASH', 'amount_minor_units': newPayments.cash},
            for (final b in newPayments.banks)
              {
                'method': 'BANK',
                'amount_minor_units': b.amount,
                'bank_name': b.name,
              },
            {'method': 'LOAN', 'amount_minor_units': newPayments.loan},
          ]
        : {
            'cash': newPayments.cash,
            'bank': newPayments.bank,
            'bank_name': ?newPayments.bankName,
            'loan': newPayments.loan,
          },
  };
}

Map<String, Object?> cancelRemainderBody({
  required String saleId,
  required Map<String, int> cancelMilliunits,
  required String refundMethod,
  int refundCashMinor = 0,
  String? bankName,
}) => {
  'sale_id': saleId,
  'refund_method': refundMethod,
  if (refundMethod == 'BOTH') 'refund_cash_minor': refundCashMinor,
  'bank_name': ?bankName,
  'lines': [
    for (final entry in cancelMilliunits.entries)
      {'sale_item_id': entry.key, 'quantity_milliunits': entry.value},
  ],
};

Map<String, Object?> stockAdjustBody({
  required String storeId,
  required String productId,
  required int deltaMilliunits,
  String? reason,
}) => {
  'store_id': storeId,
  'product_id': productId,
  'delta_milliunits': deltaMilliunits,
  'reason': ?reason,
};

Map<String, Object?> purchaseEditBody({
  required String purchaseId,
  required List<DirectPurchaseLineInput> lines,
  required int expectedEditCount,
  String? storeId,
  String? notes,
}) => {
  'purchase_id': purchaseId,
  'revision_no': expectedEditCount + 1,
  'store_id': ?storeId,
  'notes': ?notes,
  'lines': [for (final l in lines) l.toJson()],
};
