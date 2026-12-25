import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../sync/sync_outbox.dart';
import 'stock_posting.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/sales.dart';
import 'package:pos_core/warehouse.dart';

class SqflitePicklistRepository implements PicklistRepository {
  final Database _db;
  final StockPosting _posting = StockPosting();

  SqflitePicklistRepository(this._db);

  // ------------------------------------------------------------------
  // Reads
  // ------------------------------------------------------------------

  @override
  Future<List<Picklist>> getPicklists({String? status}) async {
    final where = <String>['deleted_at IS NULL'];
    final args = <Object?>[];
    if (status != null && status.isNotEmpty) {
      where.add('status = ?');
      args.add(status);
    }
    final maps = await _db.query(
      'picklists',
      where: where.join(' AND '),
      whereArgs: args,
      orderBy: 'created_at DESC',
    );
    return maps.map(Picklist.fromMap).toList();
  }

  /// The line items of one picklist, in a stable creation order (product name)
  /// so the fulfillment screen keeps the same layout between visits. Deleted
  /// lines are filtered out here, never physically removed.
  @override
  Future<List<PicklistItem>> getItems(String picklistId) async {
    final maps = await _db.query(
      'picklist_items',
      where: 'picklist_id = ? AND deleted_at IS NULL',
      whereArgs: [picklistId],
      orderBy: 'product_name COLLATE NOCASE ASC',
    );
    return maps.map(PicklistItem.fromMap).toList();
  }

  // ------------------------------------------------------------------
  // Writes
  // ------------------------------------------------------------------

  /// Creates a picklist header together with its items in one transaction. The
  /// caller supplies the fully-built models (ids, timestamps, `takenQty`); this
  /// method persists them and queues both families for the cloud.
  @override
  Future<void> createPicklist(
    Picklist picklist,
    List<PicklistItem> items,
  ) async {
    final customer = picklist.customerName.trim();
    if (customer.isEmpty) {
      throw Exception('A customer name is required.');
    }
    if (items.isEmpty) {
      throw Exception('A picklist needs at least one item.');
    }
    // Validate every line before the transaction so a bad row never leaves a
    // header behind, and recompute the total here rather than trusting the
    // caller's copy.
    final lineTotals = <String, int>{};
    for (final item in items) {
      if (item.productName.trim().isEmpty) {
        throw Exception('Every item needs a product name.');
      }
      lineTotals[item.id] = _safeLineTotal(
        item.unitPriceMinorUnits,
        item.requestedQty,
      );
    }

    await _db.transaction((txn) async {
      await txn.insert('picklists', picklist.toMap());
      for (final item in items) {
        final takenQty = item.takenQty < 0
            ? 0
            : (item.takenQty > item.requestedQty
                  ? item.requestedQty
                  : item.takenQty);
        await txn.insert('picklist_items', {
          ...item.toMap(),
          'product_name': item.productName.trim(),
          'taken_qty': takenQty,
          'line_total_minor_units': lineTotals[item.id],
        });
        await _enqueueItem(txn, item.id);
      }
      // Parent last, once its items exist: the header carries the initial
      // status and depends on nothing, but ordering it after the items keeps
      // the outbox's apply (which lands headers before items) consistent.
      await _enqueuePicklist(txn, picklist.id);
    });
  }

  /// Saves a fulfillment progress pass. Writes each item's new `takenQty`, then
  /// re-derives the header status from the full item set so a partially-ticked
  /// list reads PARTIAL, a finished one COMPLETED, and an untouched one PENDING.
  ///
  /// A COMPLETED picklist is frozen: once history is closed it can no longer be
  /// edited, so the row is left exactly as it is.
  @override
  Future<void> updateItemQuantities(
    String picklistId,
    List<PicklistItem> updatedItems,
  ) async {
    await _db.transaction((txn) async {
      final headerRows = await txn.query(
        'picklists',
        columns: ['status', 'deleted_at'],
        where: 'id = ?',
        whereArgs: [picklistId],
        limit: 1,
      );
      if (headerRows.isEmpty || headerRows.first['deleted_at'] != null) {
        throw Exception('Picklist not found.');
      }
      final currentStatus = headerRows.first['status'] as String;
      if (currentStatus == Picklist.statusCompleted) {
        throw Exception('A completed picklist can no longer be edited.');
      }

      final now = DateTime.now();
      final nowText = now.toIso8601String();
      for (final item in updatedItems) {
        final currentRows = await txn.query(
          'picklist_items',
          where: 'id = ? AND picklist_id = ? AND deleted_at IS NULL',
          whereArgs: [item.id, picklistId],
          limit: 1,
        );
        if (currentRows.isEmpty) continue;
        final current = (currentRows.first['taken_qty'] as num?)?.toInt() ?? 0;
        await _recordTakeDelta(
          txn,
          picklistId: picklistId,
          itemRow: currentRows.first,
          oldTaken: current,
          newTaken: item.takenQty,
        );
        await txn.update(
          'picklist_items',
          {'taken_qty': item.takenQty, 'updated_at': nowText},
          where: 'id = ? AND picklist_id = ? AND deleted_at IS NULL',
          whereArgs: [item.id, picklistId],
        );
        await _enqueueItem(txn, item.id);
      }

      // Re-read every active item (not just the edited subset) so the status
      // reflects the whole list even if a partial save touched only some lines.
      final itemRows = await txn.query(
        'picklist_items',
        where: 'picklist_id = ? AND deleted_at IS NULL',
        whereArgs: [picklistId],
      );
      final items = itemRows.map(PicklistItem.fromMap).toList();
      final newStatus = _deriveStatus(items);

      await txn.update(
        'picklists',
        {'status': newStatus, 'updated_at': nowText},
        where: 'id = ?',
        whereArgs: [picklistId],
      );
      await _enqueuePicklist(txn, picklistId);
    });
  }

  /// Status from the item set: everything fulfilled → COMPLETED; nothing taken
  /// at all → PENDING; any middle ground → PARTIAL. An empty set is PENDING;
  /// callers that delete the last line soft-delete the header instead.
  static String _deriveStatus(List<PicklistItem> items) {
    if (items.isEmpty) return Picklist.statusPending;
    if (items.every((i) => i.isFulfilled)) return Picklist.statusCompleted;
    if (items.every((i) => i.takenQty <= 0)) return Picklist.statusPending;
    return Picklist.statusPartial;
  }

  /// Corrects one line. Only an active, non-COMPLETED list may be edited, and
  /// only an active line: a tombstoned row is gone for every surface.
  @override
  Future<void> updatePicklistItem(PicklistItem item) async {
    final productName = item.productName.trim();
    if (productName.isEmpty) {
      throw Exception('Every item needs a product name.');
    }
    if (item.requestedQty <= 0) {
      throw Exception('Requested quantity must be a positive whole number.');
    }
    final lineTotal = _safeLineTotal(
      item.unitPriceMinorUnits,
      item.requestedQty,
    );
    await _db.transaction((txn) async {
      await _requireEditable(txn, item.picklistId);

      // Read the stored progress rather than trusting the caller's copy: the
      // edit dialog only changes the line definition, so `takenQty` must stay
      // what the warehouse actually recorded — clamped to the new ceiling.
      final existing = await txn.query(
        'picklist_items',
        columns: ['taken_qty', 'requested_qty'],
        where: 'id = ? AND picklist_id = ? AND deleted_at IS NULL',
        whereArgs: [item.id, item.picklistId],
        limit: 1,
      );
      if (existing.isEmpty) throw Exception('Item not found.');
      if (existing.first['requested_qty'] != item.requestedQty) {
        await _refuseSaleGoods(txn, item.picklistId);
      }
      final storedTaken = (existing.first['taken_qty'] as num?)?.toInt() ?? 0;
      final takenQty = storedTaken < 0
          ? 0
          : (storedTaken > item.requestedQty ? item.requestedQty : storedTaken);

      final now = DateTime.now();
      final nowText = now.toIso8601String();
      final updated = await txn.update(
        'picklist_items',
        {
          'product_name': productName,
          'requested_qty': item.requestedQty,
          'taken_qty': takenQty,
          'unit': item.unit,
          'unit_price_minor_units': item.unitPriceMinorUnits,
          // Recomputed here, never trusted from the caller, so a line total can
          // never disagree with its own quantity and price.
          'line_total_minor_units': lineTotal,
          'updated_at': nowText,
        },
        where: 'id = ? AND picklist_id = ? AND deleted_at IS NULL',
        whereArgs: [item.id, item.picklistId],
      );
      if (updated != 1) throw Exception('Item not found.');
      await _enqueueItem(txn, item.id);

      await _rederiveHeader(txn, item.picklistId, nowText);
    });
  }

  /// Largest value the cloud's `int` money columns can hold (2^31 - 1). Native
  /// edits sync through `pos-api`, so a price or line total beyond this would
  /// be rejected by the database after the local write had already happened.
  static const int _maxMinorUnits = 2147483647;

  /// Multiplies price by quantity, rejecting a negative price and an unsafe
  /// product instead of letting the value overflow the cloud column.
  static int _safeLineTotal(int unitPriceMinorUnits, int requestedQty) {
    if (unitPriceMinorUnits < 0) {
      throw Exception('Price cannot be negative.');
    }
    if (requestedQty <= 0) {
      throw Exception('Requested quantity must be a positive whole number.');
    }
    if (unitPriceMinorUnits > _maxMinorUnits ||
        (unitPriceMinorUnits != 0 &&
            requestedQty > _maxMinorUnits ~/ unitPriceMinorUnits)) {
      throw Exception('Price is too large for that quantity.');
    }
    return unitPriceMinorUnits * requestedQty;
  }

  /// Soft-deletes one line. The last active line takes the header with it, so
  /// the queue never shows an empty list.
  @override
  Future<void> deletePicklistItem(String picklistId, String itemId) async {
    await _db.transaction((txn) async {
      await _requireEditable(txn, picklistId);
      await _refuseSaleGoods(txn, picklistId);

      final now = DateTime.now();
      final nowText = now.toIso8601String();
      final updated = await txn.update(
        'picklist_items',
        {'deleted_at': nowText, 'updated_at': nowText},
        where: 'id = ? AND picklist_id = ? AND deleted_at IS NULL',
        whereArgs: [itemId, picklistId],
      );
      if (updated != 1) throw Exception('Item not found.');
      await _enqueueItem(txn, itemId);

      final remaining = await txn.query(
        'picklist_items',
        columns: ['id'],
        where: 'picklist_id = ? AND deleted_at IS NULL',
        whereArgs: [picklistId],
        limit: 1,
      );
      if (remaining.isEmpty) {
        await _softDeleteHeader(txn, picklistId, nowText);
      } else {
        await _rederiveHeader(txn, picklistId, nowText);
      }
    });
  }

  /// Soft-deletes the whole list. Its lines are tombstoned too, so a device
  /// that still holds them cannot surface one through a direct item read.
  @override
  Future<void> deletePicklist(String picklistId) async {
    await _db.transaction((txn) async {
      final headerRows = await txn.query(
        'picklists',
        columns: ['id', 'status', 'deleted_at'],
        where: 'id = ?',
        whereArgs: [picklistId],
        limit: 1,
      );
      if (headerRows.isEmpty || headerRows.first['deleted_at'] != null) {
        throw Exception('Picklist not found.');
      }
      if (headerRows.first['status'] == Picklist.statusCompleted) {
        throw Exception('A completed picklist can no longer be edited.');
      }
      await _refuseSaleGoods(txn, picklistId);
      final nowText = DateTime.now().toIso8601String();
      final itemRows = await txn.query(
        'picklist_items',
        columns: ['id'],
        where: 'picklist_id = ? AND deleted_at IS NULL',
        whereArgs: [picklistId],
      );
      for (final row in itemRows) {
        final itemId = row['id'] as String;
        await txn.update(
          'picklist_items',
          {'deleted_at': nowText, 'updated_at': nowText},
          where: 'id = ?',
          whereArgs: [itemId],
        );
        await _enqueueItem(txn, itemId);
      }
      await _softDeleteHeader(txn, picklistId, nowText);
    });
  }

  /// Refuses an edit on a missing, tombstoned or COMPLETED list.
  static Future<void> _requireEditable(
    DatabaseExecutor txn,
    String picklistId,
  ) async {
    final rows = await txn.query(
      'picklists',
      columns: ['status', 'deleted_at'],
      where: 'id = ?',
      whereArgs: [picklistId],
      limit: 1,
    );
    if (rows.isEmpty || rows.first['deleted_at'] != null) {
      throw Exception('Picklist not found.');
    }
    if (rows.first['status'] == Picklist.statusCompleted) {
      throw Exception('A completed picklist can no longer be edited.');
    }
  }

  /// The stock of a normal sale left when it was sold, so taking goods off its
  /// list would lose them: only the sale can bring them back. A collect-later
  /// sale keeps them waiting in ቀሪ እቃ, so its list may change freely.
  static Future<void> _refuseSaleGoods(
    DatabaseExecutor txn,
    String picklistId,
  ) async {
    final sale = await txn.rawQuery(
      'SELECT 1 FROM picklists p JOIN sales s ON s.id = p.sale_id '
      "WHERE p.id = ? AND s.status <> 'VOIDED' AND s.collect_later = 0",
      [picklistId],
    );
    if (sale.isNotEmpty) throw Exception(Picklist.belongsToSale);
  }

  /// Re-reads the active lines and writes the derived header status.
  static Future<void> _rederiveHeader(
    DatabaseExecutor txn,
    String picklistId,
    String nowText,
  ) async {
    final rows = await txn.query(
      'picklist_items',
      where: 'picklist_id = ? AND deleted_at IS NULL',
      whereArgs: [picklistId],
    );
    final status = _deriveStatus(rows.map(PicklistItem.fromMap).toList());
    await txn.update(
      'picklists',
      {'status': status, 'updated_at': nowText},
      where: 'id = ?',
      whereArgs: [picklistId],
    );
    await _enqueuePicklist(txn, picklistId);
  }

  /// Marks the header itself deleted and queues it.
  static Future<void> _softDeleteHeader(
    DatabaseExecutor txn,
    String picklistId,
    String nowText,
  ) async {
    await txn.update(
      'picklists',
      {'deleted_at': nowText, 'updated_at': nowText},
      where: 'id = ?',
      whereArgs: [picklistId],
    );
    await _enqueuePicklist(txn, picklistId);
  }

  // ------------------------------------------------------------------
  // Customer directory + auto-save toggle (schema 21)
  // ------------------------------------------------------------------

  @override
  Future<List<PicklistCustomer>> getCustomers() async {
    final maps = await _db.query(
      'picklist_customers',
      orderBy: 'name COLLATE NOCASE ASC',
    );
    return maps.map(PicklistCustomer.fromMap).toList();
  }

  @override
  Future<void> addCustomer(PicklistCustomer customer) async {
    final name = customer.name.trim();
    if (name.isEmpty) {
      throw Exception('A customer name is required.');
    }
    // The directory is a plain local lookup: it rides no sync outbox and never
    // touches the ledger customers/users tables.
    await _db.insert('picklist_customers', customer.toMap());
  }

  /// One-tap fulfillment: set the line's taken qty to its requested qty (or 0),
  /// then re-derive the parent status. Mirrors [updateItemQuantities]'s freeze
  /// on a COMPLETED list so closed history can never be reopened by a stray tap.
  @override
  Future<void> toggleItemTaken(
    String picklistId,
    String itemId,
    bool isTaken,
  ) async {
    await _db.transaction((txn) async {
      await _requireEditable(txn, picklistId);

      final itemRows = await txn.query(
        'picklist_items',
        where: 'id = ? AND picklist_id = ? AND deleted_at IS NULL',
        whereArgs: [itemId, picklistId],
        limit: 1,
      );
      if (itemRows.isEmpty) throw Exception('Item not found.');
      final requested = (itemRows.first['requested_qty'] as num?)?.toInt() ?? 0;
      final saleItemId = itemRows.first['sale_item_id'] as String?;

      // F1: ticking an auto-picklist line means the customer collected that
      // quantity. Lines with a pickup quantity go through _recordTakeDelta
      // (delta-based, so partial takes are recorded correctly); lines without
      // one keep the plain waiting path below.
      final itemRow = itemRows.first;
      final pickupMilli = (itemRow['pickup_milliunits'] as num?)?.toInt();
      if (pickupMilli != null && pickupMilli > 0) {
        final current = (itemRow['taken_qty'] as num?)?.toInt() ?? 0;
        await _recordTakeDelta(
          txn,
          picklistId: picklistId,
          itemRow: itemRow,
          oldTaken: current,
          newTaken: isTaken ? requested : 0,
        );
      } else if (saleItemId != null && saleItemId.isNotEmpty) {
        final existing = await txn.query(
          'sale_pickups',
          columns: ['id'],
          where: 'sale_item_id = ? AND kind = ?',
          whereArgs: [saleItemId, 'PICKUP'],
          limit: 1,
        );
        if (!isTaken && existing.isNotEmpty) {
          throw Exception(
            'This line was already collected; record a cancellation instead.',
          );
        }
        if (isTaken) {
          final item = itemRows.first;
          final pickupStoreId = item['pickup_store_id'] as String?;
          final header = await txn.query(
            'picklists',
            columns: ['created_by'],
            where: 'id = ?',
            whereArgs: [picklistId],
            limit: 1,
          );
          final lineRows = await txn.query(
            'sale_items',
            columns: [
              'sale_id',
              'product_id',
              'stock_store_id',
              'billing_quantity_milliunits',
              'unit_factor_milliunits',
              'unit_cost_mm',
            ],
            where: 'id = ?',
            whereArgs: [saleItemId],
            limit: 1,
          );
          if (lineRows.isNotEmpty && header.isNotEmpty) {
            final line = lineRows.first;
            final ordered = CollectLaterMath.lineOutMilliunits(
              billingQuantityMilliunits:
                  (line['billing_quantity_milliunits'] as num?)?.toInt(),
              unitFactorMilliunits:
                  (line['unit_factor_milliunits'] as num?)?.toInt(),
            );
            final usedRows = await txn.rawQuery(
              "SELECT COALESCE(SUM(quantity_milliunits), 0) AS used "
              "FROM sale_pickups WHERE sale_item_id = ?",
              [saleItemId],
            );
            final used = (usedRows.first['used'] as num?)?.toInt() ?? 0;
            final waiting = CollectLaterMath.waitingMilliunits(
              lineOutMilliunits: ordered,
              collectedMilliunits: used,
              cancelledMilliunits: 0,
            );
            if (existing.isEmpty && waiting > 0) {
              final pickupId = const Uuid().v4();
              await txn.insert('sale_pickups', {
                'id': pickupId,
                'sale_id': line['sale_id'],
                'sale_item_id': saleItemId,
                'kind': 'PICKUP',
                'quantity_milliunits': waiting,
                'created_by': header.first['created_by'],
                'created_at': DateTime.now().toIso8601String(),
              });
              final pickupRow = await txn.query(
                'sale_pickups',
                where: 'id = ?',
                whereArgs: [pickupId],
                limit: 1,
              );
              await SyncOutbox.upsert(txn, entityType: SyncEntities.salePickup, entityId: pickupId,
                payload: {'actor_id': pickupRow.first['created_by'], 'sale_pickup': SyncOutbox.timestampsToUtc(pickupRow.first)});
            }
            if (pickupStoreId != null && pickupStoreId.isNotEmpty) {
              final stockStoreId = line['stock_store_id'] as String?;
              if (stockStoreId != null &&
                  stockStoreId.isNotEmpty &&
                  pickupStoreId != stockStoreId) {
                await _transferForTake(
                  txn,
                  itemId: itemId,
                  line: line,
                  saleItemId: saleItemId,
                  pickupStoreId: pickupStoreId,
                  createdBy: header.first['created_by'] as String,
                  qtyMilli: waiting,
                );
              }
            }
          }
        }
      }

      final nowText = DateTime.now().toIso8601String();
      await txn.update(
        'picklist_items',
        {'taken_qty': isTaken ? requested : 0, 'updated_at': nowText},
        where: 'id = ? AND picklist_id = ?',
        whereArgs: [itemId, picklistId],
      );
      await _enqueueItem(txn, itemId);

      // Re-read the active line set so the header status reflects every item,
      // not just the one tapped.
      await _rederiveHeader(txn, picklistId, nowText);
    });
  }

  /// Transfers [qtyMilli] from the warehouse store back to the sale's stock
  /// store when a warehouse take is given to the customer. Same transaction as
  /// the take, with its own outbox operation.
  Future<void> _transferForTake(
    DatabaseExecutor txn, {
    required String itemId,
    required Map<String, Object?> line,
    required String saleItemId,
    required String pickupStoreId,
    required String createdBy,
    required int qtyMilli,
  }) async {
    final stockStoreId = line['stock_store_id'] as String?;
    if (stockStoreId == null ||
        stockStoreId.isEmpty ||
        pickupStoreId == stockStoreId) {
      return;
    }
    final productId = line['product_id'] as String;
    final now = DateTime.now();
    final operationId = const Uuid().v4();
    final source = await _posting.stockRowOrCreate(
      txn,
      pickupStoreId,
      productId,
    );
    final dest = await _posting.stockRowOrCreate(txn, stockStoreId, productId);
    await txn.insert('stock_operations', {
      'id': operationId,
      'kind': 'TRANSFER',
      'status': 'POSTED',
      'store_id': pickupStoreId,
      'to_store_id': stockStoreId,
      'notes': 'PICKUP_TO_WAREHOUSE',
      'created_by': createdBy,
      'created_at': now.toIso8601String(),
      'posted_at': now.toIso8601String(),
      'source_kind': 'PICKUP_TO_WAREHOUSE',
      'source_id': itemId,
    });
    await _posting.applyBalanceDelta(
      txn,
      stock: source,
      deltaMilliunits: -qtyMilli,
      kind: 'TRANSFER_OUT',
      quantityMilliunits: qtyMilli,
      operationId: operationId,
      seq: 0,
      userId: createdBy,
      occurredAt: now,
      saleId: line['sale_id'] as String,
      saleItemId: saleItemId,
    );
    await _posting.applyBalanceDelta(
      txn,
      stock: dest,
      deltaMilliunits: qtyMilli,
      kind: 'TRANSFER_IN',
      quantityMilliunits: qtyMilli,
      operationId: operationId,
      seq: 1,
      userId: createdBy,
      occurredAt: now,
      saleId: line['sale_id'] as String,
      saleItemId: saleItemId,
    );
    final lineCost = (line['unit_cost_mm'] as num?)?.toInt();
    if (lineCost != null) {
      await txn.update(
        'stock_movements',
        {'unit_cost_mm': lineCost},
        where: 'operation_id = ?',
        whereArgs: [operationId],
      );
    }
    await _posting.enqueueOperation(txn, operationId);
  }

  /// Records the PICKUP quantity implied by a change in [taken_qty] on an
  /// auto-picklist line that carries a pickup quantity. A negative delta is
  /// refused: collected goods cannot be un-collected, only cancelled.
  Future<void> _recordTakeDelta(
    DatabaseExecutor txn, {
    required String picklistId,
    required Map<String, Object?> itemRow,
    required int oldTaken,
    required int newTaken,
  }) async {
    final saleItemId = itemRow['sale_item_id'] as String?;
    final pickupTotal = (itemRow['pickup_milliunits'] as num?)?.toInt() ?? 0;
    if (saleItemId == null || saleItemId.isEmpty || pickupTotal <= 0) return;
    final lineRows = await txn.query(
      'sale_items',
      columns: [
        'sale_id',
        'product_id',
        'stock_store_id',
        'billing_quantity_milliunits',
        'unit_factor_milliunits',
        'unit_cost_mm',
      ],
      where: 'id = ?',
      whereArgs: [saleItemId],
      limit: 1,
    );
    if (lineRows.isEmpty) return;
    final line = lineRows.first;
    final saleRows = await txn.query(
      'sales',
      columns: ['collect_later'],
      where: 'id = ?',
      whereArgs: [line['sale_id']],
      limit: 1,
    );
    if (saleRows.isEmpty || saleRows.first['collect_later'] != 1) return;
    final requested = (itemRow['requested_qty'] as num?)?.toInt() ?? 0;
    if (requested <= 0) return;
    int part(int t) =>
        t >= requested ? pickupTotal : pickupTotal * t ~/ requested;
    final deltaMilli = part(newTaken) - part(oldTaken);
    if (deltaMilli < 0) {
      throw Exception(
        'This quantity was already given; record a cancellation in ቀሪ እቃ instead.',
      );
    }
    if (deltaMilli == 0) return;
    final header = await txn.query(
      'picklists',
      columns: ['created_by'],
      where: 'id = ?',
      whereArgs: [picklistId],
      limit: 1,
    );
    if (header.isEmpty) return;
    final pickupId = const Uuid().v4();
    await txn.insert('sale_pickups', {
      'id': pickupId,
      'sale_id': line['sale_id'],
      'sale_item_id': saleItemId,
      'kind': 'PICKUP',
      'quantity_milliunits': deltaMilli,
      'created_by': header.first['created_by'],
      'created_at': DateTime.now().toIso8601String(),
    });
    final pickupRow = await txn.query(
      'sale_pickups',
      where: 'id = ?',
      whereArgs: [pickupId],
      limit: 1,
    );
    await SyncOutbox.upsert(txn, entityType: SyncEntities.salePickup, entityId: pickupId,
      payload: {'actor_id': pickupRow.first['created_by'], 'sale_pickup': SyncOutbox.timestampsToUtc(pickupRow.first)});
    final pickupStoreId = itemRow['pickup_store_id'] as String?;
    final stockStoreId = line['stock_store_id'] as String?;
    if (pickupStoreId != null &&
        pickupStoreId.isNotEmpty &&
        stockStoreId != null &&
        stockStoreId.isNotEmpty &&
        pickupStoreId != stockStoreId) {
      await _transferForTake(
        txn,
        itemId: itemRow['id'] as String,
        line: line,
        saleItemId: saleItemId,
        pickupStoreId: pickupStoreId,
        createdBy: header.first['created_by'] as String,
        qtyMilli: deltaMilli,
      );
    }
  }

  // ------------------------------------------------------------------
  // Outbox
  // ------------------------------------------------------------------

  /// Queues a picklist header, read back straight from the transaction so the
  /// payload carries exactly the committed status and `updated_at` — the stamp
  /// the cloud compares newest-wins.
  static Future<void> _enqueuePicklist(
    DatabaseExecutor txn,
    String picklistId,
  ) async {
    final rows = await txn.query(
      'picklists',
      where: 'id = ?',
      whereArgs: [picklistId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsertRow(
      txn,
      entityType: SyncEntities.picklist,
      entityId: picklistId,
      row: rows.first,
    );
  }

  /// Queues one line item alongside its header.
  static Future<void> _enqueueItem(DatabaseExecutor txn, String itemId) async {
    final rows = await txn.query(
      'picklist_items',
      where: 'id = ?',
      whereArgs: [itemId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsertRow(
      txn,
      entityType: SyncEntities.picklistItem,
      entityId: itemId,
      row: rows.first,
    );
  }
}
