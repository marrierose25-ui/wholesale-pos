import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Long random chains of give, undo, refund, return and void on one sale with
/// odd amounts, odd prices and a discount. However the goods come back and in
/// how many steps, the money back is the money paid and the stock is whole.
void main() {
  late Database db;
  late SqfliteSaleRepository sales;
  late SqflitePickupRepository pickups;
  late SqfliteShiftRepository shifts;
  const stock = 1000000000;
  const drawer = 100000000000;
  const sizes = {'flour': 1000, 'soap': 12000, 'oil': 7000};

  Future<void> open() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    pickups = SqflitePickupRepository(db);
    shifts = SqfliteShiftRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner', 'username': 'owner', 'password_hash': 'x', 'salt': 'x', //
      'role': 'OWNER', 'created_at': now,
    });
    await db.insert('devices', {'id': 'd', 'name': 'PC', 'platform': 'Windows'});
    await db.insert('shifts', {
      'id': 'shift', 'cashier_id': 'owner', 'status': 'OPEN', //
      'opening_cash_minor_units': drawer, 'opened_at': now,
    });
    await db.insert('stores', {
      'id': 'store', 'name': 'Store', 'pos_direct_deduction': 1, //
      'created_at': now, 'updated_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'c', 'name': 'Almaz', 'created_at': now, 'updated_at': now, //
    });
    for (final MapEntry(key: id, value: size) in sizes.entries) {
      await db.insert('products', {
        'id': id, 'name': id, 'code': id, 'is_active': 1, //
        'unit': size == 1000 ? 'kg' : 'Carton',
        'pack_units_json': size == 1000
            ? null
            : '[{"unit":"Piece","factor_milliunits":$size}]',
        'selling_price_minor_units': 10000, 'bought_price_minor_units': 5000, //
        'created_at': now, 'updated_at': now,
      });
      await db.insert('store_inventory', {
        'id': 's-$id', 'store_id': 'store', 'product_id': id, //
        'on_hand_milliunits': stock, 'reorder_milliunits': 0,
        'created_at': now, 'updated_at': now,
      });
    }
  }

  Future<Sale> sell(Random r, {required bool later}) async {
    final items = [
      for (final MapEntry(key: id, value: size) in sizes.entries)
        () {
          final price = 1 + r.nextInt(r.nextBool() ? 50 : 300000);
          final quantity = 1 + r.nextInt(r.nextBool() ? 12 : 9000);
          return SaleItem(
            id: 'i-$id',
            saleId: 'sale',
            productId: id,
            stockStoreId: 'store',
            productNameSnapshot: id,
            unitPriceSnapshotMinorUnits: price,
            quantityText: '${MoneyUtils.milliunitsToString(quantity)} '
                '${size == 1000 ? 'kg' : 'Carton'}',
            billingQuantityMilliunits: quantity,
            unitFactorMilliunits: size,
            lineTotalMinorUnits:
                MoneyUtils.tryLineTotalMinorUnits(price, quantity)!,
            takeNowBillingMilliunits: 0,
          );
        }(),
    ];
    final sum = items.fold(0, (a, i) => a + i.lineTotalMinorUnits);
    final off = later && sum > 0 && r.nextBool() ? r.nextInt(sum) : 0;
    final sale = Sale(
      id: 'sale',
      receiptNumber: 'R-1',
      cashierId: 'owner',
      deviceId: 'd',
      shiftId: 'shift',
      customerId: 'c',
      customerName: 'Almaz',
      collectLater: later,
      subtotalMinorUnits: sum,
      discountMinorUnits: off,
      totalMinorUnits: sum - off,
      amountPaidMinorUnits: sum - off,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: items,
    );
    await sales.saveSale(sale);
    return sale;
  }

  Future<Map<String, int>> onHand() async => {
    for (final row in await db.query('store_inventory'))
      row['product_id'] as String: row['on_hand_milliunits'] as int,
  };

  Future<int> cash() async =>
      (await shifts.getRegisterSnapshot(DateRange.today()))['balance']!;

  /// Money the bank gave back, of cancelled goods and of the void.
  Future<int> bankBack() async =>
      (await db.rawQuery(
            "SELECT (SELECT COALESCE(SUM(refund_minor_units), 0) "
            "FROM sale_pickups WHERE refund_method = 'BANK') + "
            '(SELECT SUM(refund_bank_minor_units) FROM sales) AS n',
          )).single['n']
          as int;

  RefundWay way(Random r, int upTo) => switch (r.nextInt(3)) {
    0 => RefundWay.cash,
    1 => const RefundWay('BANK', bankName: 'CBE'),
    _ => RefundWay('BOTH', cashMinor: r.nextInt(upTo + 1), bankName: 'CBE'),
  };

  test('ቀሪ እቃ in any steps: all the money and all the goods come back', () async {
    for (var seed = 0; seed < 60; seed++) {
      final r = Random(seed);
      await open();
      final sale = await sell(r, later: true);
      final voids = seed.isOdd;
      expect(await cash(), drawer + sale.totalMinorUnits);
      for (var step = 0; step < 200; step++) {
        final waiting = (await pickups.listWaiting()).firstOrNull;
        final given = {
          for (final row in await db.rawQuery(
            "SELECT sale_item_id, SUM(CASE kind WHEN 'PICKUP' THEN 1 "
            "WHEN 'UNDO_PICKUP' THEN -1 ELSE 0 END * quantity_milliunits) AS n "
            'FROM sale_pickups GROUP BY 1',
          ))
            if (row['n'] as int > 0)
              row['sale_item_id'] as String: row['n'] as int,
        };
        if (waiting == null && given.isEmpty) break;
        if (voids && step == 6) break;
        if (given.isNotEmpty && (waiting == null || r.nextInt(3) == 0)) {
          final MapEntry(key: id, value: n) = given.entries.first;
          await pickups.undoPickup(
            saleId: 'sale',
            saleItemId: id,
            quantityMilliunits: step > 20 ? n : 1 + r.nextInt(n),
            userId: 'owner',
          );
          continue;
        }
        final some = {
          for (final l in waiting!.lines)
            if (l.waitingMilliunits > 0 && r.nextBool())
              l.saleItemId: step > 20
                  ? l.waitingMilliunits
                  : 1 + r.nextInt(l.waitingMilliunits),
        };
        if (some.isEmpty) continue;
        if (step <= 20 && r.nextBool()) {
          await pickups.recordPickup(
            saleId: 'sale', quantitiesMilliunits: some, userId: 'owner', //
          );
          continue;
        }
        final back = way(r, 1000);
        await pickups.cancelRemainder(
          saleId: 'sale',
          cancelMilliunits: some,
          refundMethod: back.method,
          refundCashMinor: back.cashMinor,
          bankName: back.bankName,
          userId: 'owner',
        );
      }
      if (voids) {
        // What was refunded before is not given back again.
        await sales.voidSale('sale', 'owner', 'x', refund: way(r, 0));
      }
      expect(await onHand(), {for (final id in sizes.keys) id: stock},
          reason: 'stock, seed $seed');
      expect(await cash() - await bankBack(), drawer, reason: 'seed $seed');
      await db.close();
    }
  });

  test('a sale returned in any steps, then voided, gives back what was paid', () async {
    for (var seed = 0; seed < 60; seed++) {
      final r = Random(seed);
      await open();
      final sale = await sell(r, later: false);
      final left = {
        for (final i in sale.items) i.productId: i.billingQuantityMilliunits!,
      };
      var revision = 0;
      var bank = 0;
      var worth = sale.totalMinorUnits;
      for (var step = 0; step < 6; step++) {
        final id = left.keys.elementAt(r.nextInt(left.length));
        final less = 1 + r.nextInt(left[id]!);
        if (less == left[id] && left.length == 1) break;
        left[id] = left[id]! - less;
        if (left[id] == 0) left.remove(id);
        int price(String id) => sale.items
            .firstWhere((i) => i.productId == id)
            .unitPriceSnapshotMinorUnits;
        final now = left.entries.fold(
          0,
          (a, e) => a + MoneyUtils.tryLineTotalMinorUnits(price(e.key), e.value)!,
        );
        final back = way(r, worth - now);
        bank += back.split(worth - now).bank;
        worth = now;
        await sales.editSale(
          SaleEdit(
            saleId: 'sale',
            expectedRevision: revision++,
            kind: 'RETURN',
            refund: back,
            newLines: [
              for (final MapEntry(:key, :value) in left.entries)
                SaleEditLine(
                  productId: key,
                  unitIndex: 0,
                  quantityMilliunits: value,
                  unitPriceMinorUnits: price(key),
                ),
            ],
            newPayments: const SalePaymentSplit(cash: 0, bank: 0, loan: 0),
          ),
          userId: 'owner',
        );
        expect(await cash() - bank, drawer + worth, reason: 'seed $seed');
      }
      await sales.voidSale('sale', 'owner', 'x', refund: RefundWay.cash);
      expect(await onHand(), {for (final id in sizes.keys) id: stock},
          reason: 'stock, seed $seed');
      expect(await cash() - bank, drawer, reason: 'void, seed $seed');
      await db.close();
    }
  });
}
