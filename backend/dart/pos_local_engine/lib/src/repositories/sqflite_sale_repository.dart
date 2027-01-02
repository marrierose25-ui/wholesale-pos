import 'dart:convert';
import 'dart:math' show max, min;

import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../sync/pending_owner_actions.dart';
import '../sync/sync_outbox.dart';
import 'feature_gate.dart';
import 'sqflite_shift_repository.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import 'sqflite_reporting_repository.dart';
import 'stock_posting.dart';
import 'reopen_stores.dart';
import 'sale_stock_quantity.dart';

class SqfliteSaleRepository implements SaleRepository {
  final Database _db;
  final SqfliteShiftRepository _shifts;

  /// Reporting queries live in [ReportingRepository]; the overrides below are
  /// thin compatibility delegates so existing [SaleRepository] consumers and
  /// tests keep working unchanged. New code should depend on
  /// [ReportingRepository] directly.
  final ReportingRepository _reporting;

  SqfliteSaleRepository(this._db, {ReportingRepository? reporting})
    : _shifts = SqfliteShiftRepository(_db),
      _reporting = reporting ?? SqfliteReportingRepository(_db);

  /// Compatibility façade — delegates to [ReportingRepository]. Scheduled for
  /// removal once all consumers migrate to the reporting contract.
  @override
  Future<void> saveSale(Sale sale) =>
      _db.transaction((txn) async {
        final actor = SyncOutbox.signedInUserId;
        if (actor != null) await _requireSale(txn, sale, actor);
        await saveSaleInTransaction(txn, sale);
      });

  static Future<void> _requireSale(
    DatabaseExecutor txn,
    Sale sale,
    String userId,
  ) async {
    var priceChanged = false;
    if (sale.customerId != 'giveaway') {
      for (final item in sale.items) {
        final price = await itemUnitPrice(
          txn,
          item.productId,
          item.unitFactorMilliunits ?? 1000,
        );
        if (price != null && price != item.unitPriceSnapshotMinorUnits) {
          priceChanged = true;
          break;
        }
      }
    }
    await requireActions(
      txn,
      userId,
      rightsOfSale(
        giveaway: sale.customerId == 'giveaway',
        loan:
            sale.payments.any(
              (p) => p.method == 'LOAN' && p.amountMinorUnits > 0,
            ) ||
            (sale.payments.isEmpty && sale.paymentMethod == 'LOAN'),
        priceChanged: priceChanged,
      ),
    );
  }

  @override
  Future<void> editSale(SaleEdit edit, {String? userId}) async {
    if (!{'ITEMS', 'PAYMENTS', 'RETURN'}.contains(edit.kind)) {
      throw Exception('Invalid sale edit kind.');
    }
    await _db.transaction((txn) async {
      await _shifts.keepDrawer(txn, () async {
        final saleRows = await txn.query(
          'sales',
          where: 'id = ?',
          whereArgs: [edit.saleId],
          limit: 1,
        );
        if (saleRows.isEmpty) throw Exception('Sale not found');
        final sale = saleRows.first;
        if (sale['status'] == 'VOIDED') {
          throw Exception('This sale is already voided.');
        }
        final pending = await txn.query(
          'void_requests',
          columns: ['id'],
          where: "sale_id = ? AND status = 'PENDING'",
          whereArgs: [edit.saleId],
          limit: 1,
        );
        if (pending.isNotEmpty) {
          throw Exception('A void request is already pending for this sale.');
        }
        final currentRevision = (sale['edit_count'] as num?)?.toInt() ?? 0;
        if (edit.expectedRevision != currentRevision) {
          throw Exception(
            'This sale was changed on another device. Open it again.',
          );
        }

        final now = DateTime.now();
        final iso = now.toIso8601String();
        final revisionId = const Uuid().v4();
        final revisionNo = currentRevision + 1;
        final oldItems = await txn.query(
          'sale_items',
          where: 'sale_id = ?',
          whereArgs: [edit.saleId],
          orderBy: 'rowid ASC',
        );
        await reopenStoresOfSale(txn, edit.saleId, userId!);
        final oldPayments = await txn.query(
          'sale_payments',
          where: 'sale_id = ?',
          whereArgs: [edit.saleId],
          orderBy: 'rowid ASC',
        );
        final discount = (sale['discount_minor_units'] as num?)?.toInt() ?? 0;

        int roundRatio(int value, int numerator, int denominator) =>
            denominator <= 0
            ? 0
            : (value * numerator + denominator ~/ 2) ~/ denominator;
        int oldQty(Object? qty, Object? factor) {
          final q = (qty as num?)?.toInt() ?? 0;
          final f = (factor as num?)?.toInt() ?? 1000;
          return roundRatio(q, f, 1000);
        }

        // Old quantities and store by product, for the stock diff.
        final oldBaseByProduct = <String, int>{};
        final storeByProduct = <String, String>{};
        final snapshotCostByProduct = <String, int?>{};
        final stockCostByProduct = <String, int?>{};
        for (final item in oldItems) {
          final productId = item['product_id'] as String;
          final stored = (item['unit_factor_milliunits'] as num?)?.toInt() ?? 1000;
          final current = await currentSaleUnitFactor(txn, item);
          final qty = CostMath.stockQty(oldQty(
            item['billing_quantity_milliunits'],
            item['unit_factor_milliunits'],
          ), stored, current);
          final lineCost = (item['unit_cost_mm'] as num?)?.toInt();
          stockCostByProduct.putIfAbsent(productId, () => lineCost == null
              ? null : CostMath.scaleByRatio(lineCost, stored, current));
          oldBaseByProduct[productId] = (oldBaseByProduct[productId] ?? 0) + qty;
          final storeId = item['stock_store_id'] as String?;
          if (storeId != null) storeByProduct.putIfAbsent(productId, () => storeId);
          snapshotCostByProduct.putIfAbsent(
            productId,
            () => (item['unit_cost_mm'] as num?)?.toInt(),
          );
        }
        final fallbackStoreId = oldItems.isEmpty
            ? null
            : oldItems.first['stock_store_id'] as String?;

        int subtotal = 0;
        final newBaseByProduct = <String, int>{};
        final newItemMaps = <Map<String, dynamic>>[];
        // A stock_movement references the original sale_item id. Reuse the old
        // line of the same product even when the quantity or price changed, or
        // deleting it during the rewrite breaks that FK.
        final consumedOldIds = <String>{};
        for (final line in edit.newLines) {
          if (line.quantityMilliunits <= 0 || line.unitPriceMinorUnits < 0) {
            throw Exception('Sale contains an invalid line item.');
          }
          if (sale['customer_id'] == 'giveaway') {
            if (line.unitPriceMinorUnits != 0) {
              throw Exception('Home/Giveaway can not be edited.');
            }
          } else if (line.unitPriceMinorUnits == 0 &&
              // A line that was already free before this rule may stay.
              !oldItems.any(
                (i) =>
                    i['product_id'] == line.productId &&
                    i['unit_price_snapshot_minor_units'] == 0,
              )) {
            throw Exception('Only Home/Giveaway can have a zero price.');
          }
          final productRows = await txn.query(
            'products',
            columns: ['name', 'unit', 'pack_units_json', 'avg_cost_mm'],
            where: 'id = ?',
            whereArgs: [line.productId],
            limit: 1,
          );
          if (productRows.isEmpty) throw Exception('A line item is not valid.');
          final productRow = productRows.first;
          final packs = Product.packUnitsFromJson(productRow['pack_units_json']);
          final currentFactor = Product.unitFactorMilliunitsForChain(
            line.unitIndex,
            packs,
          );
          final unitLabel = line.unitIndex <= 0
              ? ((productRow['unit'] as String?) ?? '').trim()
              : (line.unitIndex - 1 < packs.length ? packs[line.unitIndex - 1].unit.trim() : '');
          final oldUnit = oldItems.where((i) => i['product_id'] == line.productId &&
              (i['quantity_text'] as String? ?? '').trim().replaceFirst(RegExp(r'^\s*[\d.,]+\s*'), '').toLowerCase()
                  == unitLabel.toLowerCase()).firstOrNull;
          final factor = (oldUnit?['unit_factor_milliunits'] as num?)?.toInt() ?? currentFactor;
          final baseQty = CostMath.stockQty(roundRatio(line.quantityMilliunits, factor, 1000),
              factor, currentFactor);
          final lineTotal = roundRatio(
            line.quantityMilliunits,
            line.unitPriceMinorUnits,
            1000,
          );
          subtotal += lineTotal;
          newBaseByProduct[line.productId] =
              (newBaseByProduct[line.productId] ?? 0) + baseQty;

          final key =
              '${line.productId}|${line.quantityMilliunits}|${line.unitPriceMinorUnits}';
          final reused = oldItems.where(
            (item) =>
                '${item['product_id']}|${item['billing_quantity_milliunits']}|'
                    '${item['unit_price_snapshot_minor_units']}' ==
                key,
          );
          String? oldId;
          for (final candidate in reused) {
            final candidateId = candidate['id'] as String;
            if (!consumedOldIds.contains(candidateId)) {
              oldId = candidateId;
              break;
            }
          }
          if (oldId == null) {
            for (final item in oldItems) {
              if (item['product_id'] != line.productId) continue;
              final candidateId = item['id'] as String;
              if (!consumedOldIds.contains(candidateId)) {
                oldId = candidateId;
                break;
              }
            }
          }
          if (oldId != null) consumedOldIds.add(oldId);
          // Quantity_text carries the billed unit, the same
          // "12 kuntal" text a normal sale stores.
          final qtyText = MoneyUtils.milliunitsToString(line.quantityMilliunits);
          newItemMaps.add({
            'id': oldId ?? const Uuid().v4(),
            'sale_id': edit.saleId,
            'product_id': line.productId,
            'stock_store_id': storeByProduct[line.productId] ?? fallbackStoreId,
            'product_name_snapshot': productRow['name'],
            'unit_price_snapshot_minor_units': line.unitPriceMinorUnits,
            'quantity_text': unitLabel.isEmpty ? qtyText : '$qtyText $unitLabel',
            'billing_quantity_milliunits': line.quantityMilliunits,
            'unit_factor_milliunits': factor,
            'line_discount_minor_units': 0,
            'line_total_minor_units': lineTotal,
            'notes': oldItems
                .where((i) => i['id'] == oldId)
                .firstOrNull?['notes'],
            'unit_cost_mm': oldId == null
                ? (productRow['avg_cost_mm'] as num?)?.toInt()
                : snapshotCostByProduct[line.productId],
          });
        }
        await _refuseEditingHandledGoods(txn, oldItems, newItemMaps);
        final total = subtotal - discount;
        final oldPaymentSplit = _splitOf(sale, oldPayments);
        final giveBack = (sale['total_minor_units'] as num).toInt() - total;
        final returned = edit.kind == 'RETURN' && edit.refund != null
            ? SaleEditMath.afterRefund(oldPaymentSplit, giveBack, edit.refund!)
            : null;
        final newPayments = returned?.left ?? edit.newPayments;
        if (newPayments.total != total) {
          throw Exception('Sale totals do not match the line items or payment.');
        }
        if (newPayments.loan > 0) {
          final customerId = sale['customer_id'] as String?;
          if (customerId == null || customerId.trim().isEmpty) {
            throw Exception('Pick a saved customer to leave money on loan.');
          }
          if (customerId == 'walk-in' || customerId == 'giveaway') {
            throw Exception(
              customerId == 'giveaway'
                  ? 'Home/Giveaway cannot leave money on loan.'
                  : 'Berari pays in full. Pick a saved customer to leave money on loan.',
            );
          }
          final customer = await txn.query(
            'pos_customers',
            columns: ['id'],
            where: 'id = ? AND deleted_at IS NULL',
            whereArgs: [customerId],
            limit: 1,
          );
          if (customer.isEmpty) {
            throw Exception('Pick a saved customer to leave money on loan.');
          }
        }

        final beforeJson = jsonEncode({
          'lines': oldItems,
          'payments': oldPayments,
          'totals': {
            'subtotal': sale['subtotal_minor_units'],
            'discount': discount,
            'total': sale['total_minor_units'],
          },
        });

        final oldBankName = oldPayments
            .where((p) => p['method'] == 'BANK')
            .firstOrNull?['bank_name'] as String?;
        // An edit that names no bank keeps the ones written before.
        final newBanks = newPayments.banks.isNotEmpty
            ? newPayments.banks
            : newPayments.bankName != null
            ? [(name: newPayments.bankName, amount: newPayments.bank)]
            : SaleEditMath.banksFor(
                [
                  for (final p in oldPayments)
                    if (p['method'] == 'BANK')
                      (
                        name: p['bank_name'] as String?,
                        amount: (p['amount_minor_units'] as num).toInt(),
                      ),
                ],
                newPayments.bank,
                from: edit.refund?.bankName,
              );
        if (newBanks.any((b) => b.amount < 0) ||
            newBanks.fold(0, (sum, b) => sum + b.amount) != newPayments.bank) {
          throw Exception('Sale totals do not match the line items or payment.');
        }
        final deltas = SaleEditMath.paymentDeltas(
          oldPaymentSplit,
          newPayments,
        );
        // A return that does not say how gives back what left the payments.
        final refundCash =
            returned?.cash ??
            (edit.kind == 'RETURN' && deltas.cash < 0 ? -deltas.cash : 0);
        final refundBank =
            returned?.bank ??
            (edit.kind == 'RETURN' && deltas.bank < 0 ? -deltas.bank : 0);
        final refundShiftId = refundCash + refundBank > 0
            ? await _openShiftId(txn)
            : null;
        final refundBankName = refundBank > 0
            ? edit.refund?.bankName ?? (returned == null ? oldBankName : null)
            : null;

        final actor = await rightsUser(txn, userId);
        if (actor != null) {
          final oldQuantity = <String, int>{...oldBaseByProduct};
          final lines = <EditedLine>[
            for (final m in newItemMaps)
              (
                productId: m['product_id'] as String,
                quantity: roundRatio(
                  m['billing_quantity_milliunits'] as int,
                  m['unit_factor_milliunits'] as int,
                  1000,
                ),
                price: m['unit_price_snapshot_minor_units'] as int,
                itemPrice: await itemUnitPrice(
                  txn,
                  m['product_id'] as String,
                  m['unit_factor_milliunits'] as int,
                ),
              ),
          ];
          Map<String, int> byMethod(
            int cash,
            int loan,
            List<BankPart> banks,
          ) => {
            if (cash != 0) 'CASH': cash,
            if (loan != 0) 'LOAN': loan,
            for (final b in banks)
              if (b.amount != 0) 'BANK ${b.name ?? ''}': b.amount,
          };
          await requireActions(
            txn,
            userId,
            rightsOfSaleEdit(
              isReturn: edit.kind == 'RETURN',
              oldTotal: (sale['total_minor_units'] as num).toInt(),
              newTotal: total,
              oldQuantity: oldQuantity,
              oldPrices: {
                for (final i in oldItems)
                  (
                    i['product_id'] as String,
                    (i['unit_price_snapshot_minor_units'] as num).toInt(),
                  ),
              },
              lines: lines,
              before: byMethod(oldPaymentSplit.cash, oldPaymentSplit.loan, [
                for (final p in oldPayments)
                  if (p['method'] == 'BANK')
                    (
                      name: p['bank_name'] as String?,
                      amount: (p['amount_minor_units'] as num).toInt(),
                    ),
              ]),
              after: byMethod(newPayments.cash, newPayments.loan, newBanks),
            ),
          );
        }

        final movementIds = <String>[];
        final posting = StockPosting();
        for (final productId in {
          ...oldBaseByProduct.keys,
          ...newBaseByProduct.keys,
        }) {
          final delta =
              (newBaseByProduct[productId] ?? 0) -
              (oldBaseByProduct[productId] ?? 0);
          if (delta == 0) continue;
          final storeId = storeByProduct[productId] ?? fallbackStoreId;
          if (storeId == null) continue;
          final stock = await posting.stockRowOrNull(txn, storeId, productId);
          if (stock == null && delta > 0) {
            throw Exception('Product is not stocked in the selected store.');
          }
          if (delta > 0) {
            final updated = await txn.rawUpdate(
              'UPDATE store_inventory SET on_hand_milliunits = '
              'on_hand_milliunits - ?, updated_at = ? WHERE id = ? '
              'AND on_hand_milliunits >= ? AND deleted_at IS NULL',
              [delta, iso, stock!['id'], delta],
            );
            if (updated != 1) {
              throw Exception('Insufficient stock in the selected store.');
            }
          } else {
            final restored = -delta;
            final snapshotCost = stockCostByProduct[productId];
            if (snapshotCost != null) {
              final onHandRows = await txn.rawQuery(
                'SELECT COALESCE(SUM(on_hand_milliunits), 0) AS total '
                'FROM store_inventory WHERE product_id = ? AND deleted_at IS NULL',
                [productId],
              );
              final avgRows = await txn.query(
                'products',
                columns: ['avg_cost_mm'],
                where: 'id = ?',
                whereArgs: [productId],
                limit: 1,
              );
              final newAvg = CostMath.newAverage(
                (onHandRows.first['total'] as num?)?.toInt() ?? 0,
                (avgRows.first['avg_cost_mm'] as num?)?.toInt(),
                restored,
                snapshotCost,
              );
              await txn.update(
                'products',
                {'avg_cost_mm': newAvg},
                where: 'id = ?',
                whereArgs: [productId],
              );
            }
            if (stock == null) {
              await posting.stockRowOrCreate(txn, storeId, productId);
            } else {
              await txn.rawUpdate(
                'UPDATE store_inventory SET on_hand_milliunits = '
                'on_hand_milliunits + ?, updated_at = ? WHERE id = ?',
                [restored, iso, stock['id']],
              );
            }
          }
          // The same id the server gives this movement, so a sync pull matches
          // the two instead of counting the edit twice.
          final movementId = '$revisionId:edit:$storeId:$productId';
          movementIds.add(movementId);
          await txn.insert('stock_movements', {
            'id': movementId,
            'sale_id': edit.saleId,
            'sale_item_id': null,
            'operation_id': null,
            'kind': delta > 0 ? 'ADJUSTMENT_OUT' : 'ADJUSTMENT_IN',
            'store_id': storeId,
            'product_id': productId,
            'quantity_milliunits': delta.abs(),
            'unit_cost_mm': delta > 0 ? null : stockCostByProduct[productId],
            'occurred_at': sale['created_at'],
            'created_at': iso,
            'created_by': userId,
            // Counts in the visible stock until the cloud's copy arrives.
            'status': 'PENDING',
          });
        }

        // Update in place instead of delete-all: stock_movements and
        // sale_pickups point at the original sale_item ids, so replacing those
        // rows would break their foreign keys.
        final keepIds = <String>{
          for (final item in newItemMaps) item['id'] as String,
        };
        for (final item in newItemMaps) {
          final id = item['id'] as String;
          final existing = await txn.query(
            'sale_items',
            columns: ['id'],
            where: 'id = ?',
            whereArgs: [id],
            limit: 1,
          );
          if (existing.isEmpty) {
            await txn.insert('sale_items', item);
          } else {
            await txn.update(
              'sale_items',
              item,
              where: 'id = ?',
              whereArgs: [id],
            );
          }
        }
        for (final old in oldItems) {
          final id = old['id'] as String;
          if (keepIds.contains(id)) continue;
          await removeSaleLine(txn, id);
        }
        await _fitWarehouseListToSale(txn, sale, newItemMaps, iso, revisionId);
        await txn.delete(
          'sale_payments',
          where: 'sale_id = ?',
          whereArgs: [edit.saleId],
        );
        final newPaymentMaps = <Map<String, dynamic>>[];
        for (final entry in [
          ('CASH', newPayments.cash, null),
          for (final b in newBanks) ('BANK', b.amount, b.name),
          ('LOAN', newPayments.loan, null),
        ]) {
          if (entry.$2 <= 0) continue;
          newPaymentMaps.add({
            'id': const Uuid().v4(),
            'sale_id': edit.saleId,
            'method': entry.$1,
            'amount_minor_units': entry.$2,
            'bank_name': entry.$3,
            'created_at': iso,
          });
        }
        for (final payment in newPaymentMaps) {
          await txn.insert('sale_payments', payment);
        }
        final paymentChangeIds = <String>[];
        for (final entry in [
          ('CASH', deltas.cash),
          ('BANK', deltas.bank),
          ('LOAN', deltas.loan),
        ]) {
          if (entry.$2 == 0) continue;
          final changeId = const Uuid().v4();
          paymentChangeIds.add(changeId);
          await txn.insert('sale_payment_changes', {
            'id': changeId,
            'sale_id': edit.saleId,
            'revision_id': revisionId,
            'method': entry.$1,
            'delta_minor_units': entry.$2,
            'created_at': iso,
            'user_id': userId,
          });
        }

        final afterJson = jsonEncode({
          'lines': newItemMaps,
          'payments': newPaymentMaps,
          'totals': {'subtotal': subtotal, 'discount': discount, 'total': total},
        });
        await txn.insert('sale_revisions', {
          'id': revisionId,
          'sale_id': edit.saleId,
          'revision_no': revisionNo,
          'edited_by': userId,
          'edited_at': iso,
          'kind': edit.kind,
          'before_json': beforeJson,
          'after_json': afterJson,
          'note': edit.note,
          'refund_cash_minor_units': refundCash,
          'refund_bank_minor_units': refundBank,
          'refund_bank_name': refundBankName,
          'refund_shift_id': refundShiftId,
        });
        await _recordAccountRefund(
          txn,
          id: 'refund:$revisionId',
          customerId: sale['customer_id'] as String?,
          amount: returned?.owedAgain ?? 0,
          bank: refundBank,
          note: 'Refund for returned items',
          shiftId: refundShiftId,
          actorId: userId,
          now: iso,
        );
        await txn.update(
          'sales',
          {
            'edited_at': iso,
            'edit_count': revisionNo,
            'subtotal_minor_units': subtotal,
            'total_minor_units': total,
            'amount_paid_minor_units': total,
            'change_minor_units': 0,
            'payment_method':
                newPayments.loan > 0 &&
                    newPayments.cash == 0 &&
                    newPayments.bank == 0
                ? 'LOAN'
                : newPayments.cash > 0 && newPayments.bank > 0
                ? 'MIXED'
                : newPayments.bank > 0
                ? 'BANK'
                : 'CASH',
          },
          where: 'id = ?',
          whereArgs: [edit.saleId],
        );
        await txn.insert('audit_logs', {
          'id': const Uuid().v4(),
          'user_id': userId,
          'action': 'SALE_EDITED',
          'details':
              '${sale['receipt_number']} revision $revisionNo (${edit.kind}).'
              '${_refundText(refundCash, refundBank, refundBankName)}',
          'created_at': iso,
        });
        await SyncOutbox.upsert(
          txn,
          entityType: SyncEntities.saleEdit,
          entityId: revisionId,
          payload: {
            'revision_id': revisionId,
            'sale_id': edit.saleId,
            'revision_no': revisionNo,
            'kind': edit.kind,
            ...SyncOutbox.timestampsToUtc({'edited_at': iso}),
            'before_json': beforeJson,
            'after_json': afterJson,
            'payment_changes': [
              for (final entry in [
                ('CASH', deltas.cash),
                ('BANK', deltas.bank),
                ('LOAN', deltas.loan),
              ])
                if (entry.$2 != 0)
                  {
                    'method': entry.$1,
                    'delta_minor_units': entry.$2,
                    'created_at': iso,
                  },
            ],
            'stock_movement_ids': movementIds,
            'payment_change_ids': paymentChangeIds,
            if (refundCash + refundBank > 0)
              'refund': {
                ...RefundWay.ofAmounts(
                  refundCash,
                  refundBank,
                  refundBankName,
                ).toJson(),
                'shift_id': refundShiftId,
              },
          },
        );
      });
    });
  }

  /// After an edit or a return the warehouse gives out exactly what the sale
  /// still holds: open lines shrink, grow or go, and goods added to the sale
  /// get a list of their own. Goods already given stay given. pos-api's
  /// fitPicklistsToSale does the same for the browser.
  static Future<void> _fitWarehouseListToSale(
    Transaction txn,
    Map<String, Object?> sale,
    List<Map<String, dynamic>> newItems,
    String nowText,
    String revisionId,
  ) async {
    // A collect-later sale keeps its goods in ቀሪ እቃ and guards them there.
    if (sale['collect_later'] == 1) return;
    final saleId = sale['id'] as String;
    final rows = await txn.rawQuery(
      'SELECT pi.*, p.status AS list_status FROM picklist_items pi '
      'JOIN picklists p ON p.id = pi.picklist_id '
      'WHERE p.sale_id = ? AND p.deleted_at IS NULL '
      'AND pi.deleted_at IS NULL ORDER BY pi.rowid',
      [saleId],
    );
    if (rows.isEmpty) return;
    // A list made in the browser carries the sale line only in its own id.
    String lineOf(Map<String, Object?> r) =>
        r['sale_item_id'] as String? ??
        (r['id'] as String).replaceFirst('auto:', '');
    final byLine = {for (final i in newItems) i['id'] as String: i};
    final missing = <SaleItem>[];
    final touched = <String>{};
    for (final lineId in {...rows.map(lineOf), ...byLine.keys}) {
      final item = byLine[lineId];
      final mine = rows.where((r) => lineOf(r) == lineId).toList();
      ({int qty, int scale, String? unit})? pick;
      var factor = 1000;
      if (item != null) {
        final saleItem = SaleItem.fromMap(item);
        pick = await _pickQuantityFor(
          txn,
          saleItem,
          saleItem.billingQuantityMilliunits ?? 0,
        );
        if (mine.isEmpty) {
          missing.add(saleItem);
          continue;
        }
        bool otherUnit() => mine.any(
          (r) => (r['taken_qty'] as int) > 0 && r['unit'] != pick!.unit,
        );
        // Part of it was given in the smallest unit: go on in that one.
        if (otherUnit()) {
          pick = await _pickQuantityFor(
            txn,
            saleItem,
            saleItem.billingQuantityMilliunits ?? 0,
            small: true,
          );
        }
        // Whole cartons were given and now a part of one is asked too.
        if (otherUnit()) {
          final whole = (await _pickQuantityFor(txn, saleItem, 1000)).unit;
          // Given in a unit the sale does not know: the picker decides.
          if (mine.any(
            (r) =>
                (r['taken_qty'] as int) > 0 &&
                r['unit'] != whole &&
                r['unit'] != pick!.unit,
          )) {
            continue;
          }
          factor = saleItem.unitFactorMilliunits ?? 1000;
        }
      }
      // Compare amounts in thousandths before choosing a storage scale.
      var left = (pick?.qty ?? 0) * (1000 ~/ (pick?.scale ?? 1));
      Map<String, Object?>? open;
      bool otherGiven(Map<String, Object?> r) =>
          pick != null && (r['taken_qty'] as int) > 0 && r['unit'] != pick.unit;
      for (final r in mine) {
        final given =
            (r['taken_qty'] as int) * (1000 ~/ (r['qty_scale'] as int? ?? 1));
        left -= otherGiven(r) ? given * factor ~/ 1000 : given;
        if (r['list_status'] != Picklist.statusCompleted &&
            (open == null || !otherGiven(r))) {
          open = r;
        }
      }
      if (left < 0) left = 0;
      final keepsUnit = open != null && otherGiven(open);
      if (left > 0 && (open == null || keepsUnit)) {
        // The part the lists before have not covered, in the unit of `pick`.
        final inBilledUnit =
            pick!.qty * (1000 ~/ pick.scale) ==
            item!['billing_quantity_milliunits'];
        missing.add(
          SaleItem.fromMap({
            ...item,
            'billing_quantity_milliunits': left,
            if (!inBilledUnit) 'unit_factor_milliunits': 1000,
          }),
        );
        left = 0;
      }
      if (open == null) continue;
      final oldScale = open['qty_scale'] as int? ?? 1;
      final takenMilli = (open['taken_qty'] as int) * (1000 ~/ oldScale);
      final requestedMilli = takenMilli + left;
      final scale = oldScale == 1000 || requestedMilli % 1000 != 0 ? 1000 : 1;
      final requested = requestedMilli ~/ (1000 ~/ scale);
      final taken = takenMilli ~/ (1000 ~/ scale);
      if (requested == open['requested_qty'] &&
          scale == oldScale &&
          (keepsUnit || pick?.unit == open['unit'])) {
        continue;
      }
      touched.add(open['picklist_id'] as String);
      final price = item?['unit_price_snapshot_minor_units'] as int?;
      await txn.update(
        'picklist_items',
        requested == 0
            ? {'deleted_at': nowText, 'updated_at': nowText}
            : {
                'requested_qty': requested,
                'taken_qty': taken,
                'qty_scale': scale,
                if (pick != null && !keepsUnit) 'unit': pick.unit,
                if (item != null) ...{
                  'unit_price_minor_units': price,
                  'line_total_minor_units': item['line_total_minor_units'],
                },
                'updated_at': nowText,
              },
        where: 'id = ?',
        whereArgs: [open['id']],
      );
      await _queueRow(
        txn,
        SyncEntities.picklistItem,
        open['id'] as String,
        revisionId,
      );
    }
    for (final listId in touched) {
      final items = await txn.query(
        'picklist_items',
        columns: ['requested_qty', 'taken_qty'],
        where: 'picklist_id = ? AND deleted_at IS NULL',
        whereArgs: [listId],
      );
      final given = items.where((i) => (i['taken_qty'] as int) > 0).length;
      final done = items.every(
        (i) => (i['taken_qty'] as int) >= (i['requested_qty'] as int),
      );
      await txn.update(
        'picklists',
        {
          'updated_at': nowText,
          if (items.isEmpty) 'deleted_at': nowText,
          if (items.isNotEmpty)
            'status': done
                ? Picklist.statusCompleted
                : given > 0
                ? Picklist.statusPartial
                : Picklist.statusPending,
        },
        where: 'id = ?',
        whereArgs: [listId],
      );
      await _queueRow(txn, SyncEntities.picklist, listId, revisionId);
    }
    if (missing.isNotEmpty) {
      await _createAutoPicklistForSale(
        txn,
        Sale(
          id: saleId,
          receiptNumber: sale['receipt_number'] as String,
          cashierId: sale['cashier_id'] as String,
          deviceId: sale['device_id'] as String,
          shiftId: sale['shift_id'] as String,
          subtotalMinorUnits: 0,
          discountMinorUnits: 0,
          totalMinorUnits: 0,
          amountPaidMinorUnits: 0,
          changeMinorUnits: 0,
          customerName: sale['customer_name'] as String?,
          createdAt: DateTime.parse(nowText),
          items: missing,
        ),
      );
    }
  }

  /// Queued with the edit it belongs to: when the cloud refuses that edit, it
  /// refuses this too.
  static Future<void> _queueRow(
    Transaction txn,
    String entityType,
    String id,
    String revisionId,
  ) async => SyncOutbox.upsert(
    txn,
    entityType: entityType,
    entityId: id,
    payload: {
      SyncEntities.payloadKeys[entityType]!: (await txn.query(
        entityType == SyncEntities.picklist ? 'picklists' : 'picklist_items',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      )).single,
      'sale_edit_id': revisionId,
    },
  );

  /// Deletes a line an edit dropped. Its deduction stays in the ledger as a
  /// plain ADJUSTMENT_OUT of the sale, so the edit's return balances it and a
  /// void never restores it a second time.
  static Future<void> removeSaleLine(
    DatabaseExecutor txn,
    String saleItemId,
  ) async {
    final open = await txn.query(
      'inventory_sync_conflicts',
      columns: ['id'],
      where: 'sale_item_id = ?',
      whereArgs: [saleItemId],
      limit: 1,
    );
    if (open.isNotEmpty) {
      throw Exception(
        'This item had a stock conflict, so it can not be removed. '
        'Void the sale instead.',
      );
    }
    await txn.update(
      'stock_movements',
      {'sale_item_id': null, 'kind': 'ADJUSTMENT_OUT'},
      where: "sale_item_id = ? AND kind = 'SALE_DEDUCTION'",
      whereArgs: [saleItemId],
    );
    await txn.delete('sale_items', where: 'id = ?', whereArgs: [saleItemId]);
  }

  /// Goods of a collect-later line that were handed over, cancelled or sent to
  /// the warehouse can never be edited away.
  Future<void> _refuseEditingHandledGoods(
    Transaction txn,
    List<Map<String, Object?>> oldItems,
    List<Map<String, dynamic>> newItems,
  ) async {
    final newBaseById = {
      for (final item in newItems)
        item['id'] as String: CollectLaterMath.lineOutMilliunits(
          billingQuantityMilliunits:
              item['billing_quantity_milliunits'] as int?,
          unitFactorMilliunits: item['unit_factor_milliunits'] as int?,
        ),
    };
    for (final item in oldItems) {
      final id = item['id'] as String;
      final base = newBaseById[id] ?? 0;
      final usedRows = await txn.rawQuery(
        "SELECT COALESCE(SUM(CASE WHEN kind = 'UNDO_PICKUP' THEN -quantity_milliunits ELSE quantity_milliunits END), 0) AS qty "
        'FROM sale_pickups WHERE sale_item_id = ?',
        [id],
      );
      final used = (usedRows.first['qty'] as num).toInt();
      if (base < used) {
        throw Exception(
          '${item['product_name_snapshot']}: '
          '${MoneyUtils.milliunitsToString(used)} already handed over or cancelled.',
        );
      }
      final waitingRows = await txn.rawQuery(
        'SELECT COALESCE(SUM(pi.pickup_milliunits '
        '- pi.pickup_milliunits * MIN(pi.taken_qty, pi.requested_qty) '
        '/ pi.requested_qty), 0) AS qty '
        'FROM picklist_items pi JOIN picklists p ON p.id = pi.picklist_id '
        'WHERE pi.sale_item_id = ? AND pi.deleted_at IS NULL '
        'AND p.deleted_at IS NULL AND pi.pickup_milliunits > 0 '
        'AND pi.requested_qty > 0',
        [id],
      );
      final atWarehouse = (waitingRows.first['qty'] as num).toInt();
      if (atWarehouse > 0 && base < used + atWarehouse) {
        throw Exception(
          '${item['product_name_snapshot']}: '
          '${MoneyUtils.milliunitsToString(atWarehouse)} is at the warehouse. '
          'Cancel it in ቀሪ እቃ first.',
        );
      }
    }
  }

  /// Shared with the atomic swap path. The caller owns the transaction, so
  /// the new sale, its stock and its outbox entry roll back with a failed
  /// cancellation.
  static Future<void> saveSaleInTransaction(Transaction txn, Sale sale) async {
    // A retried local operation is a no-op. The sale, its movements and its
    // outbox row committed together, so an existing sale ID also proves the
    // original deduction was either applied or rolled back with the sale.
    final existing = await txn.query(
      'sales',
      columns: ['id'],
      where: 'id = ?',
      whereArgs: [sale.id],
      limit: 1,
    );
    if (existing.isNotEmpty) return;

    final shifts = await txn.query(
      'shifts',
      columns: ['id'],
      where: "id = ? AND status = 'OPEN'",
      whereArgs: [sale.shiftId],
      limit: 1,
    );
    if (shifts.isEmpty) {
      throw Exception('Sale requires an open register shift.');
    }
    if (sale.receiptNumber.trim().isEmpty ||
        sale.items.isEmpty ||
        sale.totalMinorUnits < 0 ||
        sale.subtotalMinorUnits < 0 ||
        sale.discountMinorUnits < 0 ||
        sale.totalMinorUnits !=
            sale.subtotalMinorUnits - sale.discountMinorUnits ||
        !{'CASH', 'BANK', 'LOAN', 'MIXED'}.contains(sale.paymentMethod)) {
      throw Exception('Sale contains invalid totals or payment method.');
    }
    var itemSubtotal = 0;
    if (sale.customerId == 'giveaway') {
      if (sale.collectLater ||
          (sale.items.first.notes ?? '').trim().isEmpty) {
        throw Exception('Home/Giveaway needs a reason, and no loan or ቀሪ እቃ.');
      }
    } else if (sale.items.any((i) => i.unitPriceSnapshotMinorUnits == 0)) {
      throw Exception('Only Home/Giveaway can have a zero price.');
    }
    for (final item in sale.items) {
      _validateLineItem(item);
      itemSubtotal += item.lineTotalMinorUnits;
      if (!sale.collectLater) continue;
      final lineQty = item.billingQuantityMilliunits ?? 0;
      final takeNow = item.takeNowBillingMilliunits ?? lineQty;
      if (takeNow < 0 || takeNow > lineQty) {
        throw Exception('Take now must be between 0 and the line quantity.');
      }
    }
    if (itemSubtotal != sale.subtotalMinorUnits) {
      throw Exception('Sale totals do not match the line items or payment.');
    }
    if (sale.payments.isNotEmpty) {
      _validatePayments(sale);
    } else if (sale.paymentMethod == 'MIXED') {
      // A mixed sale is defined by its split. Without payment rows
      // there is nothing allocating the total across cash/bank/loan.
      throw Exception('A mixed sale needs at least one payment row.');
    } else if ((sale.paymentMethod == 'CASH' &&
            (sale.amountPaidMinorUnits < sale.totalMinorUnits ||
                sale.changeMinorUnits !=
                    sale.amountPaidMinorUnits - sale.totalMinorUnits)) ||
        // BANK and LOAN both settle for exactly the total: no cash was
        // tendered at the till (a loan is money owed, not money collected).
        (sale.paymentMethod != 'CASH' &&
            sale.paymentMethod != 'MIXED' &&
            (sale.amountPaidMinorUnits != sale.totalMinorUnits ||
                sale.changeMinorUnits != 0))) {
      throw Exception('Sale totals do not match the line items or payment.');
    }
    // Any loan amount — a whole LOAN sale or the loan part of a MIXED
    // one — is money owed by a named debtor, so it needs a live customer row
    // in this same transaction.
    final loanMinorUnits = sale.payments.isNotEmpty
        ? sale.payments
              .where((p) => p.method == 'LOAN')
              .fold<int>(0, (sum, p) => sum + p.amountMinorUnits)
        : (sale.paymentMethod == 'LOAN' ? sale.totalMinorUnits : 0);
    if (loanMinorUnits > 0) {
      final customerId = sale.customerId;
      if (customerId == null || customerId.trim().isEmpty) {
        throw Exception('A loan sale needs a customer.');
      }
      if (customerId == 'walk-in' || customerId == 'giveaway') {
        throw Exception(
          customerId == 'giveaway'
              ? 'Home/Giveaway cannot leave money on loan.'
              : 'Berari pays in full. Pick a saved customer to leave money on loan.',
        );
      }
      final customer = await txn.query(
        'pos_customers',
        columns: ['id'],
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [customerId],
        limit: 1,
      );
      if (customer.isEmpty) {
        throw Exception('A loan sale needs an existing customer.');
      }
    }
    await txn.insert('sales', sale.toMap());

    for (final payment in sale.payments) {
      await txn.insert('sale_payments', payment.toMap());
    }

    for (final item in sale.items) {
      // Cost snapshot: the product's average cost at this moment is
      // frozen onto the line so a later void restoration returns stock
      // at the cost it left at, and profit reporting never restates
      // history when the average moves.
      final unitCostMm = await _productAvgCostMm(txn, item.productId);
      await txn.insert('sale_items', {
        ...item.toMap(),
        'unit_cost_mm': unitCostMm,
      });
      await _deductInventoryForLine(
        txn,
        item: item,
        actorId: sale.cashierId,
        occurredAt: sale.createdAt,
        unitCostMm: unitCostMm,
      );
    }

    if (sale.collectLater) {
      // The full line already left stock above. PICKUP rows only record how
      // much the customer took at the counter; the rest waits in the
      // ledger and is written by the Pickups screens.
      for (final item in sale.items) {
        // Warehouse (auto-picklist) lines never write a PICKUP at sale:
        // the take-now portion becomes a warehouse list line and is
        // collected when the warehouse ticks it taken.
        final storeId = item.stockStoreId;
        if (storeId != null) {
          final autoRows = await txn.query(
            'stores',
            columns: ['id'],
            where:
                'id = ? AND deleted_at IS NULL '
                'AND pos_direct_deduction = 1 AND auto_picklist = 1',
            whereArgs: [storeId],
            limit: 1,
          );
          if (autoRows.isNotEmpty) continue;
        }
        final lineQty = item.billingQuantityMilliunits ?? 0;
        final takeNow = item.takeNowBillingMilliunits ?? lineQty;
        final quantityMilliunits = CollectLaterMath.takeNowMilliunits(
          takeNowBillingMilliunits: takeNow,
          unitFactorMilliunits: item.unitFactorMilliunits,
        );
        if (quantityMilliunits <= 0) continue;
        await txn.insert(
          'sale_pickups',
          SalePickup(
            id: const Uuid().v4(),
            saleId: sale.id,
            saleItemId: item.id,
            kind: 'PICKUP',
            quantityMilliunits: quantityMilliunits,
            createdBy: sale.cashierId,
            createdAt: DateTime.now(),
          ).toMap(),
        );
      }
    }

    await _createAutoPicklistForSale(txn, sale);

    await txn.insert('audit_logs', {
      'id': const Uuid().v4(),
      'user_id': sale.cashierId,
      'action': 'SALE_COMPLETED',
      'details':
          'Total: ${MoneyUtils.formatBr(sale.totalMinorUnits)}, '
          'Lines: ${sale.items.length}',
      'created_at': DateTime.now().toIso8601String(),
    });
    await _enqueueSale(txn, sale.id);
  }

  /// A line item is valid when it is backed by a real catalogue product and
  /// a selected store, carries a positive numeric billing quantity, and its
  /// total is exactly price x quantity minus the line discount. Free-text
  /// "manual" lines and hand-entered line amounts are rejected: every new
  /// sale must originate from inventory so stock is always deducted. Rows
  /// written before this rule (productId 'MANUAL', null stock_store_id,
  /// null billing quantity) are historical data — they are read, restored
  /// and synced through their dedicated paths and never re-validated here.
  /// When a sale line draws stock from a store flagged `auto_picklist`, the
  /// warehouse needs a picklist without anyone opening "New List". One
  /// picklist per sale covers every flagged line; `sale_id` links it back so
  /// completion can stamp `sales.warehouse_fulfilled_at`.
  static Future<void> _createAutoPicklistForSale(
    Transaction txn,
    Sale sale,
  ) async {
    final storeIds = <String>{
      for (final item in sale.items)
        if (item.stockStoreId != null) item.stockStoreId!,
    };
    if (storeIds.isEmpty) return;

    final placeholders = List.filled(storeIds.length, '?').join(',');
    final autoRows = await txn.query(
      'stores',
      columns: ['id'],
      where:
          'id IN ($placeholders) AND deleted_at IS NULL '
          'AND pos_direct_deduction = 1 AND auto_picklist = 1',
      whereArgs: storeIds.toList(),
    );
    if (autoRows.isEmpty) return;
    final autoStoreIds = autoRows.map((r) => r['id'] as String).toSet();

    // Build every qualifying line first, in the unit the cashier sold
    //, so a sale with nothing to pick writes no empty header.
    final lines =
        <
          ({
            SaleItem item,
            int qty,
            int scale,
            String? unit,
            int? pickupMilliunits,
            String? pickupStoreId,
          })
        >[];
    for (final item in sale.items) {
      final storeId = item.stockStoreId;
      if (storeId == null || !autoStoreIds.contains(storeId)) continue;
      final int billed;
      int? pickupMilliunits;
      if (sale.collectLater) {
        // Only the take-now quantity is sent to the warehouse; the rest
        // waits on the Pickups desk.
        billed = item.takeNowBillingMilliunits ?? 0;
        if (billed <= 0) continue;
        pickupMilliunits = CollectLaterMath.takeNowMilliunits(
          takeNowBillingMilliunits: billed,
          unitFactorMilliunits: item.unitFactorMilliunits,
        );
        if (pickupMilliunits <= 0) continue;
      } else {
        billed = item.billingQuantityMilliunits ?? 0;
        if (billed <= 0) continue;
      }
      final pick = await _pickQuantityFor(txn, item, billed);
      if (pick.qty <= 0) continue;
      lines.add((
        item: item,
        qty: pick.qty,
        scale: pick.scale,
        unit: pick.unit,
        pickupMilliunits: pickupMilliunits,
        pickupStoreId: pickupMilliunits == null ? null : storeId,
      ));
    }
    if (lines.isEmpty) return;

    final now = DateTime.now();
    final nowText = now.toIso8601String();
    final picklistId = const Uuid().v4();
    final customer = (sale.customerName ?? '').trim().isNotEmpty
        ? sale.customerName!.trim()
        : 'Walk-in customer';
    await txn.insert('picklists', {
      'id': picklistId,
      'customer_name': customer,
      'status': Picklist.statusPending,
      'created_by': sale.cashierId,
      'sale_id': sale.id,
      'created_at': sale.createdAt.toIso8601String(),
      'updated_at': nowText,
      'deleted_at': null,
    });
    await SyncOutbox.upsertRow(
      txn,
      entityType: SyncEntities.picklist,
      entityId: picklistId,
      row: (await txn.query(
        'picklists',
        where: 'id = ?',
        whereArgs: [picklistId],
        limit: 1,
      )).single,
    );

    for (final line in lines) {
      final item = line.item;
      final itemId = const Uuid().v4();
      var lineTotalMinorUnits = item.lineTotalMinorUnits;
      if (line.pickupMilliunits != null) {
        final lineOut = CollectLaterMath.lineOutMilliunits(
          billingQuantityMilliunits: item.billingQuantityMilliunits,
          unitFactorMilliunits: item.unitFactorMilliunits,
        );
        if (lineOut > 0) {
          lineTotalMinorUnits = CostMath.scaleByRatio(
            item.lineTotalMinorUnits,
            line.pickupMilliunits!,
            lineOut,
          );
        }
      }
      await txn.insert('picklist_items', {
        'id': itemId,
        'picklist_id': picklistId,
        'sale_item_id': item.id,
        'product_name': item.productNameSnapshot,
        'requested_qty': line.qty,
        'qty_scale': line.scale,
        'taken_qty': 0,
        'unit': line.unit,
        'unit_price_minor_units': item.unitPriceSnapshotMinorUnits,
        'line_total_minor_units': lineTotalMinorUnits,
        'pickup_milliunits': line.pickupMilliunits,
        'pickup_store_id': line.pickupStoreId,
        'updated_at': nowText,
        'deleted_at': null,
      });
      await SyncOutbox.upsertRow(
        txn,
        entityType: SyncEntities.picklistItem,
        entityId: itemId,
        row: (await txn.query(
          'picklist_items',
          where: 'id = ?',
          whereArgs: [itemId],
          limit: 1,
        )).single,
      );
    }
  }

  /// A voided sale must not still be picked and shipped. Every
  /// open picklist generated for it (PENDING or PARTIAL) is cancelled the way
  /// the warehouse cancels any list — header and lines tombstoned with
  /// `deleted_at` and queued for sync — because picklists have no separate
  /// cancelled status. A list the warehouse already COMPLETED stays as the
  /// record of goods that left. The void itself puts the stock back, so
  /// nothing new goes to the warehouse (client, 2026-12-25: this replaces the
  /// "Return: ..." list of 2026-12-13). Manual picklists are never touched.
  static Future<void> _cancelSaleLinkedPicklists(
    Transaction txn,
    String saleId,
  ) async {
    final lists = await txn.query(
      'picklists',
      columns: ['id', 'status'],
      where: 'sale_id = ? AND deleted_at IS NULL',
      whereArgs: [saleId],
    );
    if (lists.isEmpty) return;
    final nowText = DateTime.now().toIso8601String();
    for (final list in lists) {
      final listId = list['id'] as String;
      if (list['status'] == Picklist.statusCompleted) continue;
      final items = await txn.query(
        'picklist_items',
        columns: ['id'],
        where: 'picklist_id = ? AND deleted_at IS NULL',
        whereArgs: [listId],
      );
      for (final item in items) {
        final itemId = item['id'] as String;
        await txn.update(
          'picklist_items',
          {'deleted_at': nowText, 'updated_at': nowText},
          where: 'id = ?',
          whereArgs: [itemId],
        );
        await SyncOutbox.upsertRow(
          txn,
          entityType: SyncEntities.picklistItem,
          entityId: itemId,
          row: (await txn.query(
            'picklist_items',
            where: 'id = ?',
            whereArgs: [itemId],
            limit: 1,
          )).single,
        );
      }
      await txn.update(
        'picklists',
        {'deleted_at': nowText, 'updated_at': nowText},
        where: 'id = ?',
        whereArgs: [listId],
      );
      await SyncOutbox.upsertRow(
        txn,
        entityType: SyncEntities.picklist,
        entityId: listId,
        row: (await txn.query(
          'picklists',
          where: 'id = ?',
          whereArgs: [listId],
          limit: 1,
        )).single,
      );
    }
  }

  /// What the warehouse picks for one sale line.
  ///
  /// The label is the unit the line was billed in — found by matching the
  /// line's `unit_factor_milliunits` against the product's unit chain — so
  /// selling 12 Piece of a carton product asks for "12 Piece", never
  /// "12 Carton". A whole number of billed units is picked as is. A fraction
  /// (1.5 Carton, 0.3 kg) is converted to the smallest unit with the same
  /// half-up rounding as the stock deduction. Fractional smallest units
  /// retain thousandths. [small] asks in the
  /// smallest unit anyway.
  static Future<({int qty, int scale, String? unit})> _pickQuantityFor(
    Transaction txn,
    SaleItem item,
    int billed, {
    bool small = false,
  }) async {
    final rows = await txn.query(
      'products',
      columns: ['unit', 'pack_units_json'],
      where: 'id = ?',
      whereArgs: [item.productId],
      limit: 1,
    );
    String? labelOf(String? raw) =>
        (raw == null || raw.trim().isEmpty) ? null : raw;
    final factor = item.unitFactorMilliunits ?? 1000;
    if (rows.isEmpty) {
      final q = WarehouseQuantity.forSale(billedMilliunits: billed,
          unitFactorMilliunits: factor, billedUnitAvailable: false);
      return (qty: q.qty, scale: q.scale, unit: null);
    }
    final biggest = rows.single['unit'] as String?;
    final packUnits = Product.packUnitsFromJson(rows.single['pack_units_json']);
    final count = packUnits.length + 1;
    String? labelAt(int i) => labelOf(i <= 0 ? biggest : packUnits[i - 1].unit);
    final smallestLabel = labelAt(count - 1);
    int? billedIndex;
    for (var i = 0; i < count; i++) {
      if (Product.unitFactorMilliunitsForChain(i, packUnits) == factor) {
        billedIndex = i;
        break;
      }
    }
    final q = WarehouseQuantity.forSale(billedMilliunits: billed,
        unitFactorMilliunits: factor, billedUnitAvailable: billedIndex != null,
        smallestUnit: small);
    return (qty: q.qty, scale: q.scale,
        unit: q.billedUnit ? labelAt(billedIndex!) : smallestLabel);
  }

  static void _validateLineItem(SaleItem item) {
    if (item.productNameSnapshot.trim().isEmpty ||
        item.quantityText.trim().isEmpty ||
        item.productId.trim().isEmpty ||
        item.productId == 'MANUAL' ||
        item.stockStoreId == null ||
        item.unitPriceSnapshotMinorUnits < 0 ||
        item.lineDiscountMinorUnits < 0 ||
        item.lineTotalMinorUnits < 0) {
      throw Exception('Sale contains an invalid line item.');
    }

    final milliunits = item.billingQuantityMilliunits;
    if (milliunits == null ||
        milliunits <= 0 ||
        (item.unitFactorMilliunits != null &&
            item.unitFactorMilliunits! <= 0)) {
      throw Exception(
        'Inventory-linked sale lines require a product, selected store, and '
        'positive quantity.',
      );
    }
    final base = MoneyUtils.tryLineTotalMinorUnits(
      item.unitPriceSnapshotMinorUnits,
      milliunits,
    );
    if (base == null) {
      throw Exception('A line item total is too large.');
    }
    if (item.lineDiscountMinorUnits > base ||
        item.lineTotalMinorUnits != base - item.lineDiscountMinorUnits) {
      throw Exception(
        'A line total does not match its unit price and quantity.',
      );
    }
  }

  /// The sale's money by kind. A sale without payment rows carries its whole
  /// total under the method in its header.
  static SalePaymentSplit _splitOf(
    Map<String, Object?> sale,
    List<Map<String, Object?>> payments,
  ) {
    int of(String method) => payments.isEmpty
        ? (sale['payment_method'] == method
              ? (sale['total_minor_units'] as num).toInt()
              : 0)
        : payments
              .where((p) => p['method'] == method)
              .fold(0, (s, p) => s + (p['amount_minor_units'] as num).toInt());
    return SalePaymentSplit(cash: of('CASH'), bank: of('BANK'), loan: of('LOAN'));
  }

  static Future<String?> _openShiftId(DatabaseExecutor txn) async {
    final shifts = await txn.query(
      'shifts',
      columns: ['id'],
      where: "status = 'OPEN'",
      limit: 1,
    );
    return shifts.firstOrNull?['id'] as String?;
  }

  static String _refundText(int cash, int bank, String? bankName) => [
    if (cash > 0) ' ${MoneyUtils.formatBr(cash)} given back in cash.',
    if (bank > 0)
      ' ${MoneyUtils.formatBr(bank)} given back by '
          '${bankName == null || bankName.isEmpty ? 'bank' : bankName}.',
  ].join();

  /// The money a void of [sale] gives back, and what it does to the customer's
  /// account.
  ///
  /// `total` is what was paid for the sale, less what ቀሪ እቃ refunds gave back
  /// already, plus `repaid`: what the customer repaid beyond the debt that
  /// survives the void (owner decision 2026-12-13). Voiding drops this sale's
  /// loan and its loan cancellations out of the derived balance, so the
  /// surviving debt is `outstanding - loan + loanCancels`.
  ///
  /// `account` is what the customer's account has to be charged so that it is
  /// right again: the repaid money that goes back, or money given back earlier
  /// for goods that were never paid.
  static Future<({int total, int cash, int account, bool repaid})> _voidMoney(
    DatabaseExecutor txn,
    Map<String, Object?> sale,
  ) async {
    final saleId = sale['id'] as String;
    final paid = _splitOf(
      sale,
      await txn.query(
        'sale_payments',
        where: 'sale_id = ?',
        whereArgs: [saleId],
      ),
    );
    final cancelled = {
      for (final row in await txn.rawQuery(
        'SELECT refund_method, SUM(refund_minor_units) AS amount '
        "FROM sale_pickups WHERE sale_id = ? AND kind = 'CANCEL' "
        'GROUP BY refund_method',
        [saleId],
      ))
        row['refund_method'] as String? ?? 'CASH':
            (row['amount'] as num?)?.toInt() ?? 0,
    };
    final customerId = sale['customer_id'] as String?;
    var repaid = 0;
    if (paid.loan > 0 && customerId != null && customerId.isNotEmpty) {
      final after =
          await customerOutstandingMinorUnits(txn, customerId) -
          paid.loan +
          (cancelled['LOAN'] ?? 0);
      if (after < 0) repaid = -after;
    }
    final cashLeft = paid.cash - (cancelled['CASH'] ?? 0);
    final bankLeft = paid.bank - (cancelled['BANK'] ?? 0);
    final total = max(0, cashLeft + bankLeft + repaid);
    return (
      total: total,
      cash: (cashLeft + repaid).clamp(0, total),
      account: max(repaid, -(cashLeft + bankLeft)),
      repaid: repaid > 0,
    );
  }

  @override
  Future<int> voidRefundAmount(String saleOrRequestId, {String? userId}) async {
    final rows = await _db.rawQuery(
      'SELECT * FROM sales WHERE id = COALESCE('
      '(SELECT sale_id FROM void_requests WHERE id = ?), ?)',
      [saleOrRequestId, saleOrRequestId],
    );
    if (rows.isEmpty || rows.first['status'] == 'VOIDED') return 0;
    return (await _voidMoney(_db, rows.first)).total;
  }

  /// Marks [sale] VOIDED with the money given back by [refund], and puts the
  /// customer's account right. The money itself is in the sale's refund
  /// columns; the register reads it from there.
  Future<void> _voidInTransaction(
    Transaction txn, {
    required Map<String, Object?> sale,
    required RefundWay? refund,
    required String reason,
    required String actorId,
    required String now,
  }) async {
    if (sale['status'] == 'VOIDED') throw Exception('Sale is already voided');
    if (refund != null) {
      refund.check();
      if (refund.method == 'LOAN') {
        throw Exception('Choose how to give the money back.');
      }
    }
    final saleId = sale['id'] as String;
    final money = await _voidMoney(txn, sale);
    if (money.repaid && money.total > 0 && refund == null) {
      throw VoidRefundRequiredException(money.total);
    }
    final given =
        refund?.split(money.total) ??
        (cash: money.cash, bank: money.total - money.cash);
    final shiftId = await _openShiftId(txn);
    if (money.repaid && shiftId == null) {
      throw Exception(
        'Open a shift first: the refund is paid out of the cash drawer.',
      );
    }
    final bankName = given.bank <= 0
        ? null
        : refund != null
        ? refund.bankName
        : (await txn.query(
                'sale_payments',
                columns: ['bank_name'],
                where: "sale_id = ? AND method = 'BANK'",
                whereArgs: [saleId],
                limit: 1,
              )).firstOrNull?['bank_name']
              as String?;
    final updated = await txn.update(
      'sales',
      {
        'status': 'VOIDED',
        'void_reason': reason,
        'voided_at': now,
        'voided_by': actorId,
        'voided_shift_id': shiftId,
        'refund_cash_minor_units': given.cash,
        'refund_bank_minor_units': given.bank,
        'refund_bank_name': bankName,
      },
      where: "id = ? AND status != 'VOIDED'",
      whereArgs: [saleId],
    );
    if (updated != 1) throw Exception('Sale is no longer voidable');
    await _restoreInventoryForSale(
      txn,
      saleId: saleId,
      actorId: actorId,
      now: now,
    );
    await _recordAccountRefund(
      txn,
      id: 'refund:$saleId',
      customerId: sale['customer_id'] as String?,
      amount: money.account,
      bank: given.bank,
      note: 'Refund for voided sale',
      shiftId: shiftId,
      actorId: actorId,
      now: now,
    );
    final total = (sale['total_minor_units'] as num?)?.toInt() ?? 0;
    await txn.insert('audit_logs', {
      'id': const Uuid().v4(),
      'user_id': actorId,
      'action': 'SALE_VOIDED',
      'details':
          'Sale of ${MoneyUtils.formatBr(total)} voided. Reason: $reason'
          '${_refundText(given.cash, given.bank, bankName)}',
      'created_at': now,
    });
  }

  /// Charges the customer's account with money they got back ([id] starts with
  /// 'refund:'), so the derived balance stays right. The register does not
  /// count this row. Not queued for sync: the cloud writes the same row (same
  /// id) when it applies the void or the return.
  static Future<void> _recordAccountRefund(
    Transaction txn, {
    required String id,
    required String? customerId,
    required int amount,
    required int bank,
    required String note,
    required String? shiftId,
    required String actorId,
    required String now,
  }) async {
    if (amount <= 0 || customerId == null || customerId.isEmpty) return;
    final byBank = min(bank, amount);
    await txn.insert('credit_repayments', {
      'id': id,
      'customer_id': customerId,
      'cash_minor_units': byBank - amount,
      'bank_minor_units': -byBank,
      'note': note,
      'shift_id': shiftId,
      'created_by': actorId,
      'created_at': now,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    await txn.insert('audit_logs', {
      'id': const Uuid().v4(),
      'user_id': actorId,
      'action': 'CREDIT_REFUND',
      'details': '$note: ${MoneyUtils.formatBr(amount)} on the account.',
      'created_at': now,
    });
  }

  /// What the customer still owes: the loan parts of their
  /// COMPLETED sales, minus the debt their LOAN collect-later cancellations
  /// already credited, minus everything collected. Voided sales and their
  /// CANCEL rows drop out of both sides automatically.
  static Future<int> customerOutstandingMinorUnits(
    DatabaseExecutor txn,
    String customerId,
  ) async {
    final debtRows = await txn.rawQuery(
      '''
      SELECT COALESCE(SUM(
        CASE
          WHEN EXISTS (SELECT 1 FROM sale_payments p WHERE p.sale_id = s.id)
            THEN COALESCE((SELECT SUM(p.amount_minor_units) FROM sale_payments p
                           WHERE p.sale_id = s.id AND p.method = 'LOAN'), 0)
          WHEN s.payment_method = 'LOAN' THEN s.total_minor_units
          ELSE 0
        END), 0) AS debt
      FROM sales s
      WHERE s.customer_id = ? AND s.status = 'COMPLETED'
      ''',
      [customerId],
    );
    final loanCancelRows = await txn.rawQuery(
      '''
      SELECT COALESCE(SUM(pk.refund_minor_units), 0) AS credited
      FROM sale_pickups pk
      JOIN sales cs ON cs.id = pk.sale_id
      WHERE cs.customer_id = ? AND cs.status = 'COMPLETED'
        AND pk.kind = 'CANCEL' AND pk.refund_method = 'LOAN'
      ''',
      [customerId],
    );
    final repaidRows = await txn.rawQuery(
      'SELECT COALESCE(SUM(cash_minor_units + bank_minor_units), 0) AS repaid '
      'FROM credit_repayments WHERE customer_id = ?',
      [customerId],
    );
    final debt = (debtRows.first['debt'] as num).toInt();
    final credited = (loanCancelRows.first['credited'] as num).toInt();
    final repaid = (repaidRows.first['repaid'] as num).toInt();
    return debt - credited - repaid;
  }

  /// A payments list is valid when every tender is positive, names a known
  /// method, belongs to this sale, uses cash, loan and each bank at most once, and sums
  /// exactly to the sale total. The header `paymentMethod` must be the value
  /// [deriveSalePaymentMethod] computes from the split, and the flat
  /// amount-paid/change fields keep their per-method contract: CASH records
  /// the tendered amount with change, MIXED records the collected cash+bank
  /// with no change, BANK/LOAN settle for the total as before.
  static void _validatePayments(Sale sale) {
    final seen = <(String, String?)>{};
    var allocated = 0;
    for (final payment in sale.payments) {
      if (payment.id.trim().isEmpty ||
          payment.saleId != sale.id ||
          !{'CASH', 'BANK', 'LOAN'}.contains(payment.method) ||
          payment.amountMinorUnits <= 0 ||
          !seen.add((
            payment.method,
            payment.method == 'BANK' ? payment.bankName : null,
          ))) {
        throw Exception('Sale contains an invalid payment.');
      }
      allocated += payment.amountMinorUnits;
    }
    if (allocated != sale.totalMinorUnits ||
        deriveSalePaymentMethod(sale.payments) != sale.paymentMethod) {
      throw Exception('Sale payments do not match the sale total.');
    }
    final collected = sale.payments
        .where((p) => p.method == 'CASH' || p.method == 'BANK')
        .fold(0, (sum, p) => sum + p.amountMinorUnits);
    final valid = switch (sale.paymentMethod) {
      'CASH' =>
        sale.amountPaidMinorUnits >= sale.totalMinorUnits &&
            sale.changeMinorUnits ==
                sale.amountPaidMinorUnits - sale.totalMinorUnits,
      'MIXED' =>
        sale.amountPaidMinorUnits == collected && sale.changeMinorUnits == 0,
      _ =>
        sale.amountPaidMinorUnits == sale.totalMinorUnits &&
            sale.changeMinorUnits == 0,
    };
    if (!valid) {
      throw Exception('Sale totals do not match the line items or payment.');
    }
  }

  /// Converts a billed quantity (milliunits of the unit the price was quoted
  /// per) into stock milliunits of the product's smallest unit. A null or
  /// 1000 factor means the line was billed in the smallest unit already.
  /// The result is what `store_inventory` and the movement ledger always
  /// speak.
  static int baseMilliunitsFor(int billedMilliunits, int? factorMilliunits) {
    final factor = factorMilliunits ?? 1000;
    if (factor <= 0 || factor == 1000) return billedMilliunits;
    return (billedMilliunits * factor + 500) ~/ 1000;
  }

  /// Applies one inventory-linked line inside the caller's transaction. The
  /// conditional UPDATE is the final oversell guard; the movement insert is
  /// the durable, deterministic identity of this exact deduction.
  /// The product's current `avg_cost_mm`, or null when unknown.
  static Future<int?> _productAvgCostMm(
    Transaction txn,
    String productId,
  ) async {
    final rows = await txn.query(
      'products',
      columns: ['avg_cost_mm'],
      where: 'id = ?',
      whereArgs: [productId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return (rows.first['avg_cost_mm'] as num?)?.toInt();
  }

  /// Total live on-hand across every store — the weight the average cost
  /// is taken over (stock is valued shop-wide, not per store).
  static Future<int> _totalOnHandMilliunits(
    Transaction txn,
    String productId,
  ) async {
    final rows = await txn.rawQuery(
      'SELECT COALESCE(SUM(on_hand_milliunits), 0) AS total '
      'FROM store_inventory '
      'WHERE product_id = ? AND deleted_at IS NULL',
      [productId],
    );
    return (rows.first['total'] as num).toInt();
  }

  static Future<void> _deductInventoryForLine(
    Transaction txn, {
    required SaleItem item,
    required String actorId,
    required DateTime occurredAt,
    int? unitCostMm,
  }) async {
    final storeId = item.stockStoreId;
    if (storeId == null) return;
    final quantity = baseMilliunitsFor(
      item.billingQuantityMilliunits!,
      item.unitFactorMilliunits,
    );
    final rows = await txn.rawQuery(
      '''
      SELECT si.id, si.on_hand_milliunits
      FROM store_inventory si
      JOIN stores s ON s.id = si.store_id
      JOIN products p ON p.id = si.product_id
      WHERE si.store_id = ?
        AND si.product_id = ?
        AND si.deleted_at IS NULL
        AND s.deleted_at IS NULL
        AND s.pos_direct_deduction = 1
        AND p.is_active = 1
      LIMIT 1
      ''',
      [storeId, item.productId],
    );
    if (rows.isEmpty) {
      throw Exception(
        'The selected product is not available for direct sale in this store.',
      );
    }
    final onHand = (rows.first['on_hand_milliunits'] as num).toInt();
    if (onHand < quantity) {
      throw Exception('Insufficient stock in the selected store.');
    }

    final now = DateTime.now().toIso8601String();
    final updated = await txn.rawUpdate(
      '''
      UPDATE store_inventory
      SET on_hand_milliunits = on_hand_milliunits - ?, updated_at = ?
      WHERE id = ?
        AND deleted_at IS NULL
        AND on_hand_milliunits >= ?
      ''',
      [quantity, now, rows.first['id'], quantity],
    );
    if (updated != 1) {
      throw Exception('Insufficient stock in the selected store.');
    }
    await txn.insert('stock_movements', {
      'id': 'stock:${item.id}:deduct',
      'sale_id': item.saleId,
      'sale_item_id': item.id,
      'kind': 'SALE_DEDUCTION',
      'store_id': storeId,
      'product_id': item.productId,
      'quantity_milliunits': quantity,
      'unit_cost_mm': unitCostMm,
      'occurred_at': occurredAt.toIso8601String(),
      'created_at': now,
      'created_by': actorId,
    });
  }

  /// The stock rows of a sale's edits: this device's own name the sale, those
  /// that came from the cloud name the edit. Takes the sale id twice.
  static const editMovementsWhere =
      'sale_item_id IS NULL AND (sale_id = ? OR operation_id IN '
      '(SELECT id FROM sale_revisions WHERE sale_id = ?))';

  /// Restores only movements that were actually deducted. This is deliberately
  /// driven by the ledger's original store/product/quantity, not by mutable
  /// catalogue or store-selection state. Missing deductions (for example a
  /// cloud-rejected offline sale) never inflate stock.
  Future<void> _restoreInventoryForSale(
    Transaction txn, {
    required String saleId,
    required String actorId,
    required String now,
  }) async {
    await reopenStoresOfSale(txn, saleId, actorId);
    final deductions = await txn.query(
      'stock_movements',
      where: "sale_id = ? AND kind = 'SALE_DEDUCTION'",
      whereArgs: [saleId],
      orderBy: 'rowid ASC',
    );
    final sizeTargets = <(String, String), int>{};
    final sizeCosts = <String, int>{};
    final sizeCostQty = <String, int>{};
    final changedProducts = <String>{};
    for (final item in await txn.query('sale_items', where: 'sale_id = ?', whereArgs: [saleId])) {
      final store = item['stock_store_id'] as String?;
      if (store == null) continue;
      final product = item['product_id'] as String;
      final stored = (item['unit_factor_milliunits'] as num?)?.toInt() ?? 1000;
      final current = await currentSaleUnitFactor(txn, item);
      if (stored != current) changedProducts.add(product);
      final sold = CostMath.smallestQtyMilli(
          billingQtyMilli: (item['billing_quantity_milliunits'] as num?)?.toInt(),
          unitFactorMilli: stored);
      final cancelled = (await txn.rawQuery(
          "SELECT COALESCE(SUM(quantity_milliunits), 0) AS n FROM sale_pickups WHERE sale_item_id = ? AND kind = 'CANCEL'",
          [item['id']])).single['n'] as int;
      final original = max(0, sold - cancelled);
      final target = CostMath.stockQty(original, stored, current);
      final key = (store, product);
      sizeTargets[key] = (sizeTargets[key] ?? 0) + target;
      final cost = (item['unit_cost_mm'] as num?)?.toInt();
      if (cost != null) {
        sizeCosts[product] = (sizeCosts[product] ?? 0) + original * cost;
        sizeCostQty[product] = (sizeCostQty[product] ?? 0) + target;
      }
    }
    final beforeSize = <String, (int, int?)>{};
    for (final product in changedProducts) {
      beforeSize[product] = (await _totalOnHandMilliunits(txn, product),
          await _productAvgCostMm(txn, product));
    }
    // Edits moved stock after the original deductions. Their net per store and
    // product is what the void still owes (+) or already got back (-).
    final editNet = <(String, String), int>{};
    for (final row in await txn.rawQuery(
      'SELECT store_id, product_id, SUM(CASE '
      "WHEN kind = 'ADJUSTMENT_IN' THEN -quantity_milliunits "
      'ELSE quantity_milliunits END) AS qty '
      'FROM stock_movements WHERE $editMovementsWhere '
      "AND kind IN ('ADJUSTMENT_IN', 'ADJUSTMENT_OUT') "
      "AND status <> 'REJECTED' GROUP BY store_id, product_id",
      [saleId, saleId],
    )) {
      editNet[(row['store_id'] as String, row['product_id'] as String)] =
          (row['qty'] as num).toInt();
    }
    // Goods an edit added and ቀሪ እቃ then refunded came back already.
    for (final row in await txn.rawQuery(
      'SELECT store_id, product_id, SUM(cancelled - deducted) AS qty FROM ('
      'SELECT COALESCE(m.store_id, i.stock_store_id) AS store_id, '
      'i.product_id, COALESCE(m.quantity_milliunits, 0) AS deducted, '
      '(SELECT COALESCE(SUM(p.quantity_milliunits), 0) FROM sale_pickups p '
      "WHERE p.sale_item_id = i.id AND p.kind = 'CANCEL') AS cancelled "
      'FROM sale_items i LEFT JOIN stock_movements m '
      "ON m.sale_item_id = i.id AND m.kind = 'SALE_DEDUCTION' "
      'WHERE i.sale_id = ?) WHERE cancelled > deducted '
      'AND store_id IS NOT NULL GROUP BY store_id, product_id',
      [saleId],
    )) {
      final key = (row['store_id'] as String, row['product_id'] as String);
      final net = editNet[key];
      if (net != null) editNet[key] = net - (row['qty'] as num).toInt();
    }
    Future<void> postEditReversal(
      (String, String) key,
      int net,
      int? costMm,
    ) => txn.insert('stock_movements', {
      'id': 'void-edit:$saleId:${key.$1}:${key.$2}',
      'sale_id': saleId,
      'kind': net > 0 ? 'ADJUSTMENT_IN' : 'ADJUSTMENT_OUT',
      'store_id': key.$1,
      'product_id': key.$2,
      'quantity_milliunits': net.abs(),
      'unit_cost_mm': costMm,
      'occurred_at': now,
      'created_at': now,
      'created_by': actorId,
    });
    final alreadyBack = {
      for (final e in editNet.entries)
        if (e.value < 0) e.key: -e.value,
    };

    for (final deduction in deductions) {
      final itemId = deduction['sale_item_id'] as String;
      final restored = await txn.query(
        'stock_movements',
        columns: ['id'],
        where: "sale_item_id = ? AND kind = 'VOID_RESTORATION'",
        whereArgs: [itemId],
        limit: 1,
      );
      if (restored.isNotEmpty) continue;

      final deductedQuantity = deduction['quantity_milliunits'] as int;
      // The remainder already cancelled from a collect-later line
      // came back through PICKUP_CANCEL, so the void only restores what was
      // still out of the shop. Never restore more than was deducted.
      final canceledRows = await txn.rawQuery(
        "SELECT COALESCE(SUM(quantity_milliunits), 0) AS qty "
        "FROM sale_pickups WHERE sale_item_id = ? AND kind = 'CANCEL'",
        [itemId],
      );
      final alreadyCanceled =
          ((canceledRows.first['qty']) as num?)?.toInt() ?? 0;
      var quantity = deductedQuantity - alreadyCanceled;
      if (quantity > deductedQuantity) quantity = deductedQuantity;
      if (quantity <= 0) continue;
      final productId = deduction['product_id'] as String;
      final key = (deduction['store_id'] as String, productId);
      final back = alreadyBack[key] ?? 0;
      final skipped = back < quantity ? back : quantity;
      if (skipped > 0) alreadyBack[key] = back - skipped;
      final returning = quantity - skipped;

      // Restocked units come back at the cost snapshot frozen on the sale
      // line. A NULL snapshot (unknown cost) leaves the
      // average untouched; the movement still records the current average.
      final lineRows = await txn.query(
        'sale_items',
        columns: ['unit_cost_mm'],
        where: 'id = ?',
        whereArgs: [itemId],
        limit: 1,
      );
      final snapshotCost = lineRows.isEmpty
          ? null
          : (lineRows.first['unit_cost_mm'] as num?)?.toInt();
      var movementCostMm = await _productAvgCostMm(txn, productId);
      if (snapshotCost != null && returning > 0) {
        final onHandBefore = await _totalOnHandMilliunits(txn, productId);
        final avgBefore = await _productAvgCostMm(txn, productId);
        final newAvg = CostMath.newAverage(
          onHandBefore,
          avgBefore,
          returning,
          snapshotCost,
        );
        await txn.update(
          'products',
          {'avg_cost_mm': newAvg},
          where: 'id = ?',
          whereArgs: [productId],
        );
        movementCostMm = snapshotCost;
      }

      final updated = await txn.rawUpdate(
        '''
        UPDATE store_inventory
        SET on_hand_milliunits = on_hand_milliunits + ?, updated_at = ?
        WHERE id = (
          SELECT id FROM store_inventory
          WHERE store_id = ? AND product_id = ? AND deleted_at IS NULL
          ORDER BY rowid DESC
          LIMIT 1
        )
        ''',
        [returning, now, deduction['store_id'], deduction['product_id']],
      );
      if (updated != 1) {
        throw Exception(
          'The original stock row is missing; void was rolled back.',
        );
      }
      await txn.insert('stock_movements', {
        'id': 'stock:$itemId:restore',
        'sale_id': saleId,
        'sale_item_id': itemId,
        'kind': 'VOID_RESTORATION',
        'store_id': deduction['store_id'],
        'product_id': deduction['product_id'],
        'quantity_milliunits': quantity,
        'unit_cost_mm': movementCostMm,
        'occurred_at': now,
        'created_at': now,
        'created_by': actorId,
      });
    }

    for (final entry in editNet.entries) {
      final (storeId, productId) = entry.key;
      if (entry.value < 0) {
        final out = -entry.value - (alreadyBack[entry.key] ?? 0);
        if (out > 0) await postEditReversal(entry.key, -out, null);
        continue;
      }
      if (entry.value == 0) continue;
      final lineRows = await txn.query(
        'sale_items',
        columns: ['unit_cost_mm'],
        where: 'sale_id = ? AND product_id = ?',
        whereArgs: [saleId, productId],
        limit: 1,
      );
      final snapshotCost = lineRows.isEmpty
          ? null
          : (lineRows.first['unit_cost_mm'] as num?)?.toInt();
      final avgBefore = await _productAvgCostMm(txn, productId);
      if (snapshotCost != null) {
        await txn.update(
          'products',
          {
            'avg_cost_mm': CostMath.newAverage(
              await _totalOnHandMilliunits(txn, productId),
              avgBefore,
              entry.value,
              snapshotCost,
            ),
          },
          where: 'id = ?',
          whereArgs: [productId],
        );
      }
      final updated = await txn.rawUpdate(
        'UPDATE store_inventory '
        'SET on_hand_milliunits = on_hand_milliunits + ?, updated_at = ? '
        'WHERE store_id = ? AND product_id = ? AND deleted_at IS NULL',
        [entry.value, now, storeId, productId],
      );
      if (updated != 1) {
        throw Exception(
          'The original stock row is missing; void was rolled back.',
        );
      }
      await postEditReversal(entry.key, entry.value, snapshotCost ?? avgBefore);
    }
    for (final entry in sizeTargets.entries.where((e) => changedProducts.contains(e.key.$2))) {
      final (store, product) = entry.key;
      final gave = (await txn.rawQuery('''
        SELECT COALESCE(SUM(CASE WHEN kind = 'ADJUSTMENT_OUT' THEN -quantity_milliunits
          ELSE quantity_milliunits END), 0) AS n FROM stock_movements
        WHERE sale_id = ? AND store_id = ? AND product_id = ?
          AND (kind = 'VOID_RESTORATION' OR id LIKE ?)
      ''', [saleId, store, product, 'void-edit:$saleId:%'])).single['n'] as int;
      final extra = entry.value - gave;
      if (extra == 0) continue;
      await txn.rawUpdate('UPDATE store_inventory SET on_hand_milliunits = on_hand_milliunits + ?, '
          'updated_at = ? WHERE store_id = ? AND product_id = ? AND deleted_at IS NULL',
          [extra, now, store, product]);
      await txn.insert('stock_movements', {
        'id': 'void-size:$saleId:$store:$product', 'sale_id': saleId,
        'kind': extra > 0 ? 'ADJUSTMENT_IN' : 'ADJUSTMENT_OUT',
        'store_id': store, 'product_id': product, 'quantity_milliunits': extra.abs(),
        'unit_cost_mm': sizeCostQty[product] == null || sizeCostQty[product] == 0 ? null
            : CostMath.scaleByRatio(sizeCosts[product]!, 1, sizeCostQty[product]!),
        'occurred_at': now, 'created_at': now, 'created_by': actorId,
      });
    }
    for (final product in changedProducts) {
      final qty = sizeCostQty[product] ?? 0;
      if (qty == 0) continue;
      final (onHand, avg) = beforeSize[product]!;
      final cost = CostMath.scaleByRatio(sizeCosts[product]!, 1, qty);
      await txn.update('products', {'avg_cost_mm': CostMath.newAverage(onHand, avg, qty, cost)},
          where: 'id = ?', whereArgs: [product]);
    }
  }

  /// Reserves the next sequential receipt number for today, e.g.
  /// `REC-20261021-0007`. Numbers are allocated in a transaction so a retail
  /// audit can follow them in order. They are internal identifiers only and
  /// are never shown in the sales-history interface.
  ///
  /// The day's counter alone is not enough: `sales.receipt_number` is UNIQUE
  /// locally, and a register that has pulled the shop's history already holds
  /// other tills' numbers for today (the pull namespaces only the ones that
  /// clash on the way in, never the first). The counter only remembers what
  /// THIS till handed out, so a second device joining the shop would be told
  /// `0001` — a number already in the book — and `saveSale` would fail on the
  /// unique index. The till could not take a single payment until it was
  /// restarted with a bumped counter. Allocation therefore starts above the
  /// highest receipt present locally for the day.
  @override
  Future<List<SaleRevision>> getSaleRevisions(
    String saleId, {
    String? userId,
  }) async {
    await requireFeature(
      _db,
      userId,
      feature: 'history',
      aliases: const ['register_history', 'pos'],
    );
    final rows = await _db.rawQuery(
      'SELECT r.*, u.username AS edited_by_name FROM sale_revisions r '
      'LEFT JOIN users u ON u.id = r.edited_by '
      'WHERE r.sale_id = ? ORDER BY r.revision_no ASC',
      [saleId],
    );
    return rows.map(SaleRevision.fromMap).toList();
  }

  @override
  Future<String> nextReceiptNumber({String? userId}) async {
    await requireFeature(_db, userId, feature: 'pos');
    final now = DateTime.now();
    final day =
        '${now.year}'
        '${now.month.toString().padLeft(2, '0')}'
        '${now.day.toString().padLeft(2, '0')}';
    final key = 'receipt-$day';
    final prefix = 'REC-$day-';

    final next = await _db.transaction((txn) async {
      final rows = await txn.query(
        'counters',
        columns: ['value'],
        where: 'name = ?',
        whereArgs: [key],
        limit: 1,
      );
      var value = rows.isEmpty ? 1 : (rows.first['value'] as int) + 1;
      // `substr(...,n,8)` reads the padded run of digits only, so a receipt the
      // pull tagged (`REC-…-0004#bf4aca21`) still counts as used, and the run
      // keeps counting past 9,999 instead of folding 10000 back onto 1000.
      final used = await txn.rawQuery(
        'SELECT MAX(CAST(substr(receipt_number, ?, 8) AS INTEGER)) AS top '
        'FROM sales WHERE receipt_number LIKE ?',
        [prefix.length + 1, '$prefix%'],
      );
      final highest = (used.first['top'] as int?) ?? 0;
      if (value <= highest) value = highest + 1;
      await txn.insert('counters', {
        'name': key,
        'value': value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return value;
    });

    return '$prefix${next.toString().padLeft(4, '0')}';
  }

  @override
  Future<void> voidSale(
    String saleId,
    String userId,
    String reason, {
    RefundWay? refund,
  }) async {
    if (reason.trim().isEmpty || reason.trim().length > 240) {
      throw Exception('A void reason of 1 to 240 characters is required.');
    }
    await _db.transaction((txn) async {
      await _shifts.keepDrawer(txn, () async {
        final saleMaps = await txn.query(
          'sales',
          where: 'id = ?',
          whereArgs: [saleId],
        );
        if (saleMaps.isEmpty) {
          throw Exception('Sale not found');
        }
        await requireAction(txn, userId, 'sale_void');
        final now = DateTime.now().toIso8601String();
        await _voidInTransaction(
          txn,
          sale: saleMaps.first,
          refund: refund,
          reason: reason.trim(),
          actorId: userId,
          now: now,
        );

        // A direct owner void also settles any pending cashier request for the
        // same sale so it stops showing up in the approval queue. The rows are
        // read first, because each settled request still has to reach the cloud:
        // the local queue would otherwise drain while the server kept it PENDING
        // forever and kept showing a decision that has already been made.
        final settled = await txn.query(
          'void_requests',
          columns: ['id'],
          where: "sale_id = ? AND status = ?",
          whereArgs: [saleId, VoidRequest.statusPending],
        );
        await txn.update(
          'void_requests',
          {
            'status': VoidRequest.statusApproved,
            'decided_by': userId,
            'decided_at': DateTime.now().toIso8601String(),
          },
          where: "sale_id = ? AND status = ?",
          whereArgs: [saleId, VoidRequest.statusPending],
        );
        for (final row in settled) {
          await _enqueueVoidRequest(txn, row['id'] as String);
        }

        // The void is authoritative locally but the cloud must re-verify the
        // owner through pos-api: record the pending transition in
        // the same transaction so it survives restarts until authorized.
        await _cancelSaleLinkedPicklists(txn, saleId);
        await PendingOwnerActions.record(
          txn,
          kind: PendingOwnerActions.voidSale,
          targetId: saleId,
          localUserId: userId,
          reason: reason.trim(),
        );
        await _enqueueSale(txn, saleId);
      });
    });
  }

  /// Queries historical sales. Search matches product names, quantity
  /// descriptions, notes, customer name, cashier username, and void reason —
  /// never receipt numbers. [period] and [status] are optional filters.
  @override
  Future<List<Sale>> getSales({
    String? userId,
    String? searchQuery,
    DateRange? period,
    String? status,
    int? limit,
  }) async {
    await requireFeature(
      _db,
      userId,
      feature: 'history',
      // Dashboard and Reports are made of these sales.
      aliases: const ['register_history', 'dashboard', 'reports'],
    );
    final where = <String>[];
    final args = <dynamic>[];

    // Training-account sales stay inside the demo login. They can still be in
    // this database (written before the outbox guard, or pulled from a cloud
    // that an un-updated till kept feeding), and a history list the dashboard
    // totals disagree with is worse than either being wrong.
    where.add(notDemoOperator('sales.cashier_id'));

    if (period != null) {
      where.add('sales.created_at >= ? AND sales.created_at < ?');
      args.add(period.start.toIso8601String());
      args.add(period.end.toIso8601String());
    }
    if (status != null && status.isNotEmpty && status != 'ALL') {
      where.add('sales.status = ?');
      args.add(status);
    }

    final query = searchQuery?.trim();
    if (query != null && query.isNotEmpty) {
      final pattern = '%${SaleRepository.escapeLike(query.toLowerCase())}%';
      const escape = r" ESCAPE '\'";
      where.add('''
        (LOWER(COALESCE(sales.customer_name, '')) LIKE ?$escape
         OR LOWER(COALESCE(sales.void_reason, '')) LIKE ?$escape
         OR LOWER(users.username) LIKE ?$escape
         OR EXISTS (
              SELECT 1 FROM sale_items si
              WHERE si.sale_id = sales.id
                AND (LOWER(si.product_name_snapshot) LIKE ?$escape
                 OR LOWER(si.quantity_text) LIKE ?$escape
                 OR LOWER(COALESCE(si.notes, '')) LIKE ?$escape)))
      ''');
      args.addAll(List.filled(6, pattern));
    }

    final sql = StringBuffer('''
      SELECT sales.*, users.username AS cashier_name,
        EXISTS (
          SELECT 1 FROM void_requests vr
          WHERE vr.sale_id = sales.id AND vr.status = 'PENDING'
        ) AS has_pending_void_request,
        (SELECT MAX(p.updated_at) FROM picklists p
         WHERE p.sale_id = sales.id AND p.status = 'COMPLETED'
           AND p.deleted_at IS NULL) AS warehouse_fulfilled_at
      FROM sales
      LEFT JOIN users ON sales.cashier_id = users.id
    ''');
    if (where.isNotEmpty) sql.write(' WHERE ${where.join(' AND ')}');
    sql.write(' ORDER BY sales.created_at DESC');
    if (limit != null) {
      sql.write(' LIMIT ?');
      args.add(limit);
    }

    final saleMaps = await _db.rawQuery(sql.toString(), args);
    return _hydrate(saleMaps);
  }

  @override
  Future<List<Sale>> getRecentSales({String? userId, int limit = 5}) {
    return getSales(userId: userId, limit: limit);
  }

  /// Voids that must be reviewed at shift close. Mirrors the cash calculation
  /// in [ShiftRepository.getShiftSummary] exactly.
  @override
  Future<List<Sale>> getVoidedSalesForShift(
    String shiftId, {
    String? userId,
  }) async {
    await requireFeature(
      _db,
      userId,
      feature: 'history',
      aliases: const ['register_history'],
    );
    final saleMaps = await _db.query(
      'sales',
      where:
          "status = 'VOIDED' AND "
          '${notDemoOperator('cashier_id')} AND '
          '(voided_shift_id = ? OR (voided_shift_id IS NULL AND shift_id = ?))',
      whereArgs: [shiftId, shiftId],
      orderBy: 'created_at DESC',
    );
    return _hydrate(saleMaps);
  }

  /// A cashier (or owner) flags a completed sale for voiding. The sale is left
  /// `COMPLETED` until an owner approves the request, so revenue and the drawer
  /// are unchanged in the meantime.
  @override
  Future<void> requestVoid(String saleId, String userId, String reason) async {
    if (reason.trim().isEmpty || reason.trim().length > 240) {
      throw Exception('A void reason of 1 to 240 characters is required.');
    }
    await _db.transaction((txn) async {
      final saleMaps = await txn.query(
        'sales',
        columns: ['status'],
        where: 'id = ?',
        whereArgs: [saleId],
        limit: 1,
      );
      if (saleMaps.isEmpty) throw Exception('Sale not found');
      if (saleMaps.first['status'] != 'COMPLETED') {
        throw Exception('Only a completed sale can be flagged for voiding.');
      }
      final users = await txn.query(
        'users',
        columns: ['is_active'],
        where: 'id = ?',
        whereArgs: [userId],
        limit: 1,
      );
      if (users.isEmpty || users.first['is_active'] != 1) {
        throw Exception('An active user is required.');
      }
      final pending = await txn.query(
        'void_requests',
        columns: ['id'],
        where: "sale_id = ? AND status = 'PENDING'",
        whereArgs: [saleId],
        limit: 1,
      );
      if (pending.isNotEmpty) {
        throw Exception('A void request is already pending for this sale.');
      }
      // The same id on every device: two people without a connection who ask
      // for the same sale ask one question, not two.
      final asked = await txn.query(
        'void_requests',
        columns: ['id'],
        where: 'sale_id = ?',
        whereArgs: [saleId],
      );
      final requestId = 'vr:$saleId:${asked.length}';
      await txn.insert('void_requests', {
        'id': requestId,
        'sale_id': saleId,
        'requested_by': userId,
        'reason': reason.trim(),
        'status': VoidRequest.statusPending,
        'created_at': DateTime.now().toIso8601String(),
      });
      await txn.insert('audit_logs', {
        'id': const Uuid().v4(),
        'user_id': userId,
        'action': 'VOID_REQUESTED',
        'details': 'Void requested for sale $saleId. Reason: ${reason.trim()}',
        'created_at': DateTime.now().toIso8601String(),
      });
      await _enqueueVoidRequest(txn, requestId);
    });
  }

  /// Pending void requests, newest first, each with the targeted sale hydrated
  /// for display. Owner-only surface, but readable by any caller.
  @override
  Future<List<VoidRequest>> getPendingVoidRequests({String? userId}) async {
    await requireAction(_db, userId, 'approve_requests');
    final rows = await _db.rawQuery(
      '''
      SELECT vr.*, users.username AS requester_name
      FROM void_requests vr
      LEFT JOIN users ON vr.requested_by = users.id
      INNER JOIN sales ON vr.sale_id = sales.id
      WHERE vr.status = ?
        AND sales.status = 'COMPLETED'
        AND ${notDemoOperator('vr.requested_by')}
      ORDER BY vr.created_at DESC
    ''',
      [VoidRequest.statusPending],
    );
    if (rows.isEmpty) return [];
    final sales = await _salesByIds(
      rows.map((row) => row['sale_id'] as String).toList(),
    );
    final byId = {for (final sale in sales) sale.id: sale};
    return rows
        .map(
          (row) => VoidRequest(
            id: row['id'] as String,
            saleId: row['sale_id'] as String,
            requestedBy: row['requested_by'] as String,
            requesterName: row['requester_name'] as String?,
            reason: row['reason'] as String,
            status: row['status'] as String,
            createdAt: DateTime.parse(row['created_at'] as String),
            decidedBy: row['decided_by'] as String?,
            decidedAt: row['decided_at'] == null
                ? null
                : DateTime.parse(row['decided_at'] as String),
            sale: byId[row['sale_id'] as String],
          ),
        )
        .toList();
  }

  /// Owner approves a pending request: the sale is voided exactly as a direct
  /// owner void would be, then the request is closed out.
  @override
  Future<void> approveVoidRequest(
    String requestId,
    String ownerId, {
    RefundWay? refund,
  }) async {
    await _db.transaction((txn) async {
      await _shifts.keepDrawer(txn, () async {
        final asked = await txn.query(
          'void_requests',
          columns: ['requested_by'],
          where: 'id = ?',
          whereArgs: [requestId],
          limit: 1,
        );
        await requireDecision(
          txn,
          ownerId,
          'sale_void',
          requestedBy: asked.firstOrNull?['requested_by'] as String?,
        );
        final requests = await txn.query(
          'void_requests',
          where: 'id = ?',
          whereArgs: [requestId],
          limit: 1,
        );
        if (requests.isEmpty) throw Exception('Void request not found');
        if (requests.first['status'] != VoidRequest.statusPending) {
          throw Exception('This void request has already been decided.');
        }
        final saleId = requests.first['sale_id'] as String;
        final reason = requests.first['reason'] as String;

        final saleMaps = await txn.query(
          'sales',
          where: 'id = ?',
          whereArgs: [saleId],
        );
        if (saleMaps.isEmpty) throw Exception('Sale not found');
        final now = DateTime.now().toIso8601String();
        await _voidInTransaction(
          txn,
          sale: saleMaps.first,
          refund: refund,
          reason: reason,
          actorId: ownerId,
          now: now,
        );

        await txn.update(
          'void_requests',
          {
            'status': VoidRequest.statusApproved,
            'decided_by': ownerId,
            'decided_at': now,
          },
          where: 'id = ?',
          whereArgs: [requestId],
        );

        await txn.insert('audit_logs', {
          'id': const Uuid().v4(),
          'user_id': ownerId,
          'action': 'VOID_REQUEST_APPROVED',
          'details': 'Void request $requestId approved for sale $saleId.',
          'created_at': now,
        });
        await _cancelSaleLinkedPicklists(txn, saleId);
        await _enqueueSale(txn, saleId);
        await _enqueueVoidRequest(txn, requestId);
        await PendingOwnerActions.record(
          txn,
          kind: PendingOwnerActions.approveVoid,
          targetId: requestId,
          localUserId: ownerId,
        );
      });
    });
  }

  /// Owner rejects a pending request; the sale is left untouched.
  @override
  Future<void> rejectVoidRequest(String requestId, String ownerId) async {
    await _db.transaction((txn) async {
      await requireDecision(txn, ownerId, 'sale_void');
      final requests = await txn.query(
        'void_requests',
        where: 'id = ?',
        whereArgs: [requestId],
        limit: 1,
      );
      if (requests.isEmpty) throw Exception('Void request not found');
      if (requests.first['status'] != VoidRequest.statusPending) {
        throw Exception('This void request has already been decided.');
      }
      await txn.update(
        'void_requests',
        {
          'status': VoidRequest.statusRejected,
          'decided_by': ownerId,
          'decided_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [requestId],
      );
      await txn.insert('audit_logs', {
        'id': const Uuid().v4(),
        'user_id': ownerId,
        'action': 'VOID_REQUEST_REJECTED',
        'details':
            'Void request $requestId rejected. '
            'Reason given: ${requests.first['reason']}',
        'created_at': DateTime.now().toIso8601String(),
      });
      await PendingOwnerActions.record(
        txn,
        kind: PendingOwnerActions.rejectVoid,
        targetId: requestId,
        localUserId: ownerId,
      );
      await _enqueueVoidRequest(txn, requestId);
    });
  }

  /// Loads sales by id (with cashier name and pending-request flag hydrated).
  Future<List<Sale>> _salesByIds(List<String> ids) async {
    if (ids.isEmpty) return [];
    final placeholders = List.filled(ids.length, '?').join(',');
    final maps = await _db.rawQuery('''
      SELECT sales.*, users.username AS cashier_name,
        EXISTS (
          SELECT 1 FROM void_requests vr
          WHERE vr.sale_id = sales.id AND vr.status = 'PENDING'
        ) AS has_pending_void_request,
        (SELECT MAX(p.updated_at) FROM picklists p
         WHERE p.sale_id = sales.id AND p.status = 'COMPLETED'
           AND p.deleted_at IS NULL) AS warehouse_fulfilled_at
      FROM sales
      LEFT JOIN users ON sales.cashier_id = users.id
      WHERE sales.id IN ($placeholders)
    ''', ids);
    return _hydrate(maps);
  }

  /// Completed revenue and sale count per calendar day across [period],
  /// ordered oldest to newest, for the dashboard trend chart. Loan sales are
  /// money owed rather than collected, so they are left out of the trend.
  @override
  Future<List<Map<String, dynamic>>> getRevenueTrend(
    DateRange period, {
    String? userId,
  }) async {
    return _reporting.getRevenueTrend(period, userId: userId);
  }

  /// Appends the current state of a sale (row + its items) to the outbox, in
  /// the caller's transaction. The cloud receives the whole aggregate so it can
  /// reconstruct the sale; re-enqueueing on void simply sends the newer state.
  static Future<void> _enqueueSale(Transaction txn, String saleId) async {
    final saleRow = await txn.query(
      'sales',
      where: 'id = ?',
      whereArgs: [saleId],
      limit: 1,
    );
    if (saleRow.isEmpty) return;
    final items = await txn.query(
      'sale_items',
      where: 'sale_id = ?',
      whereArgs: [saleId],
      orderBy: 'rowid ASC',
    );
    final payments = await txn.query(
      'sale_payments',
      where: 'sale_id = ?',
      whereArgs: [saleId],
      orderBy: 'rowid ASC',
    );
    final pickups = await txn.query(
      'sale_pickups',
      where: 'sale_id = ?',
      whereArgs: [saleId],
      orderBy: 'created_at ASC, id ASC',
    );
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.sale,
      entityId: saleId,
      payload: {
        'sale': saleRow.first,
        'items': items,
        'payments': payments,
        // Initial PICKUP rows travel with the sale so the server applies the
        // sale, its stock deduction and the take-now ledger atomically.
        'pickups': pickups,
      },
    );
  }

  Future<void> _enqueueVoidRequest(Transaction txn, String requestId) async {
    final rows = await txn.query(
      'void_requests',
      where: 'id = ?',
      whereArgs: [requestId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsertRow(
      txn,
      entityType: SyncEntities.voidRequest,
      entityId: requestId,
      row: rows.first,
    );
  }

  Future<List<Sale>> _hydrate(List<Map<String, Object?>> saleMaps) async {
    if (saleMaps.isEmpty) return [];

    final ids = saleMaps.map((map) => map['id'] as String).toList();
    final itemsBySale = <String, List<SaleItem>>{};
    final paymentsBySale = <String, List<SalePayment>>{};
    final refundsBySale = <String, Map<String, int>>{};
    const chunkSize = 400;
    for (var start = 0; start < ids.length; start += chunkSize) {
      final end = start + chunkSize > ids.length
          ? ids.length
          : start + chunkSize;
      final chunk = ids.sublist(start, end);
      final placeholders = List.filled(chunk.length, '?').join(',');
      final itemMaps = await _db.query(
        'sale_items',
        where: 'sale_id IN ($placeholders)',
        whereArgs: chunk,
        orderBy: 'rowid ASC',
      );
      final cancellations = <String, Map<String, Object?>>{};
      final rows = await _db.rawQuery(
        "SELECT sale_item_id, SUM(quantity_milliunits) AS cancelled_quantity_milliunits, "
        "SUM(refund_minor_units) AS refund_minor_units FROM sale_pickups "
        "WHERE kind = 'CANCEL' AND sale_id IN ($placeholders) GROUP BY sale_item_id",
        chunk,
      );
      for (final row in rows) {
        cancellations[row['sale_item_id'] as String] = row;
      }
      for (final row in itemMaps) {
        final item = SaleItem.fromMap({...row, ...?cancellations[row['id']]});
        itemsBySale.putIfAbsent(item.saleId, () => []).add(item);
      }
      final paymentMaps = await _db.query(
        'sale_payments',
        where: 'sale_id IN ($placeholders)',
        whereArgs: chunk,
        orderBy: 'rowid ASC',
      );
      for (final row in paymentMaps) {
        final payment = SalePayment.fromMap(row);
        paymentsBySale.putIfAbsent(payment.saleId, () => []).add(payment);
      }
      final refundMaps = await _db.rawQuery(
        "SELECT sale_id, refund_method, SUM(refund_minor_units) AS amount "
        "FROM sale_pickups WHERE kind = 'CANCEL' AND sale_id IN ($placeholders) "
        'GROUP BY sale_id, refund_method',
        chunk,
      );
      for (final row in refundMaps) {
        final method = row['refund_method'] as String? ?? 'CASH';
        refundsBySale.putIfAbsent(row['sale_id'] as String, () => {})[method] =
            (row['amount'] as num?)?.toInt() ?? 0;
      }
    }

    return saleMaps.map((map) {
      final saleId = map['id'] as String;
      return Sale(
        id: saleId,
        receiptNumber: map['receipt_number'] as String,
        cashierId: map['cashier_id'] as String,
        deviceId: map['device_id'] as String,
        shiftId: map['shift_id'] as String? ?? '',
        customerName: map['customer_name'] as String?,
        customerId: map['customer_id'] as String?,
        paymentMethod: map['payment_method'] as String,
        collectLater: map['collect_later'] == 1 || map['collect_later'] == true,
        subtotalMinorUnits: map['subtotal_minor_units'] as int,
        discountMinorUnits: map['discount_minor_units'] as int,
        totalMinorUnits: map['total_minor_units'] as int,
        amountPaidMinorUnits: map['amount_paid_minor_units'] as int,
        changeMinorUnits: map['change_minor_units'] as int,
        status: map['status'] as String,
        voidReason: map['void_reason'] as String?,
        voidedAt: map['voided_at'] == null
            ? null
            : DateTime.parse(map['voided_at'] as String),
        voidedBy: map['voided_by'] as String?,
        voidedShiftId: map['voided_shift_id'] as String?,
        refundCashMinorUnits:
            (map['refund_cash_minor_units'] as num?)?.toInt() ?? 0,
        refundBankMinorUnits:
            (map['refund_bank_minor_units'] as num?)?.toInt() ?? 0,
        refundBankName: map['refund_bank_name'] as String?,
        createdAt: DateTime.parse(map['created_at'] as String),
        syncedAt: map['synced_at'] != null
            ? DateTime.parse(map['synced_at'] as String)
            : null,
        cashierName: map['cashier_name'] as String?,
        hasPendingVoidRequest:
            (map['has_pending_void_request'] as int? ?? 0) == 1,
        warehouseFulfilledAt: map['warehouse_fulfilled_at'] == null
            ? null
            : DateTime.parse(map['warehouse_fulfilled_at'] as String),
        editCount: (map['edit_count'] as num?)?.toInt() ?? 0,
        editedAt: map['edited_at'] == null
            ? null
            : DateTime.tryParse(map['edited_at'] as String),
        items: itemsBySale[saleId] ?? const [],
        payments: paymentsBySale[saleId] ?? const [],
        refundsByMethodMinorUnits: refundsBySale[saleId] ?? const {},
      );
    }).toList();
  }

  /// Revenue figures for the dashboard. Voided sales are always excluded.
  /// Loan sales collect no money, so they stay out of every revenue figure,
  /// but they are real completed sales and DO count toward the sales count.
  /// Defaults to today so the dashboard resets at local midnight purely by
  /// date filtering — records are never deleted.
  @override
  Future<Map<String, int>> getDashboardStats({
    String? userId,
    DateRange? period,
  }) async {
    return _reporting.getDashboardStats(userId: userId, period: period);
  }

  @override
  Future<List<Map<String, dynamic>>> getAuditLogs({
    String? userId,
    int limit = 500,
  }) async {
    return _reporting.getAuditLogs(userId: userId, limit: limit);
  }

  @override
  Future<int> getTodayRevenue({String? userId}) async {
    return _reporting.getTodayRevenue(userId: userId);
  }

  /// Revenue by entered product name for the reports screen. Quantities are
  /// summed in milliunits; lines with manual totals contribute revenue but no
  /// numeric quantity. Loan sales are excluded — their money was never
  /// collected.
  @override
  Future<List<Map<String, dynamic>>> getProductSalesSummary({
    String? userId,
    DateRange? period,
  }) async {
    return _reporting.getProductSalesSummary(userId: userId, period: period);
  }

  @override
  Future<List<Map<String, dynamic>>> getCashierPerformance({
    String? userId,
    DateRange? period,
  }) async {
    return _reporting.getCashierPerformance(userId: userId, period: period);
  }
}
