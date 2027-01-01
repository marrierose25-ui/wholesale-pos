import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../sync/sync_outbox.dart';
import 'feature_gate.dart';
import 'stock_posting.dart';
import 'package:pos_contracts/pos_contracts.dart';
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
      await requireAction(txn, SyncOutbox.signedInUserId, 'warehouse');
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
    List<PicklistItem> updatedItems, {
    String? userId,
  }) async {
    await _db.transaction((txn) async {
      await requireAction(txn, userId ?? SyncOutbox.signedInUserId, 'warehouse_fill');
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
        // Someone else may have given from it since the screen was opened.
        if (item.takenWas != null &&
            item.qtyScale != currentRows.first['qty_scale']) {
          throw Exception('This list changed meanwhile. Open it again.');
        }
        final given = item.takenQty - (item.takenWas ?? current);
        final taken = current + given;
        if (taken < 0 || taken > (currentRows.first['requested_qty'] as int)) {
          throw Exception('More than the list has can not be given.');
        }
        await _recordTakeDelta(
          txn,
          picklistId: picklistId,
          itemRow: currentRows.first,
          oldTaken: current,
          newTaken: taken,
          userId: userId,
        );
        await txn.update(
          'picklist_items',
          {'taken_qty': taken, 'updated_at': nowText},
          where: 'id = ? AND picklist_id = ? AND deleted_at IS NULL',
          whereArgs: [item.id, picklistId],
        );
        await _enqueueItem(txn, item.id, given: given);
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
      await requireAction(txn, SyncOutbox.signedInUserId, 'list_delete');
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
      await requireAction(txn, SyncOutbox.signedInUserId, 'list_delete');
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

  @override
  Future<void> undoGive(
    String picklistId,
    String itemId,
    int quantity, {
    required String userId,
  }) async {
    if (quantity <= 0) {
      throw Exception('Enter a quantity above zero.');
    }
    await _db.transaction((txn) async {
      await requireAction(txn, userId, 'give_undo');
      final lists = await txn.rawQuery(
        'SELECT p.customer_name, s.status AS sale_status FROM picklists p '
        'LEFT JOIN sales s ON s.id = p.sale_id '
        'WHERE p.id = ? AND p.deleted_at IS NULL',
        [picklistId],
      );
      if (lists.isEmpty) throw Exception('Picklist not found.');
      if (lists.single['sale_status'] == 'VOIDED') {
        throw Exception('This sale is voided.');
      }
      final rows = await txn.query(
        'picklist_items',
        where: 'id = ? AND picklist_id = ? AND deleted_at IS NULL',
        whereArgs: [itemId, picklistId],
      );
      if (rows.isEmpty) throw Exception('Item not found.');
      final item = PicklistItem.fromMap(rows.single);
      if (quantity > item.takenQty) {
        throw Exception('Only ${item.formatQty(item.takenQty)} can be undone.');
      }
      final newTaken = item.takenQty - quantity;
      // A swap or return can take the line off its sale after it was given:
      // there is nothing left to give again.
      final gone = await txn.rawQuery(
        'SELECT 1 FROM picklist_items p JOIN picklists l ON l.id = p.picklist_id '
        'WHERE p.id = ? AND l.sale_id IS NOT NULL AND NOT EXISTS ('
        'SELECT 1 FROM sale_items i WHERE i.sale_id = l.sale_id '
        "AND i.id IN (p.sale_item_id, REPLACE(p.id, 'auto:', '')))",
        [itemId],
      );
      if (gone.isNotEmpty && newTaken < item.requestedQty) {
        throw Exception('This item is no longer on the sale.');
      }
      await _recordTakeDelta(
        txn,
        picklistId: picklistId,
        itemRow: rows.single,
        oldTaken: item.takenQty,
        newTaken: newTaken,
        userId: userId,
        undo: true,
      );
      final nowText = DateTime.now().toIso8601String();
      await txn.update(
        'picklist_items',
        {
          'taken_qty': newTaken,
          'undone_qty': (rows.single['undone_qty'] as int) + quantity,
          'updated_at': nowText,
        },
        where: 'id = ?',
        whereArgs: [itemId],
      );
      await _enqueueItem(txn, itemId, given: -quantity, undone: quantity);
      await _rederiveHeader(txn, picklistId, nowText);
      await txn.insert('audit_logs', {
        'id': const Uuid().v4(),
        'user_id': userId,
        'action': 'PICKLIST_GIVE_UNDONE',
        'details': 'Undid giving ${item.formatQty(quantity)} ${item.unit ?? ''} '
            'of ${item.productName} to ${lists.single['customer_name']}.',
        'created_at': nowText,
      });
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
    bool undo = false,
  }) async {
    final stockStoreId = line['stock_store_id'] as String?;
    if (stockStoreId == null ||
        stockStoreId.isEmpty ||
        pickupStoreId == stockStoreId) {
      return;
    }
    final (fromStore, toStore) = undo
        ? (stockStoreId, pickupStoreId)
        : (pickupStoreId, stockStoreId);
    final productId = line['product_id'] as String;
    final now = DateTime.now();
    final operationId = const Uuid().v4();
    final source = await _posting.stockRowOrCreate(
      txn,
      fromStore,
      productId,
    );
    final dest = await _posting.stockRowOrCreate(txn, toStore, productId);
    await txn.insert('stock_operations', {
      'id': operationId,
      'kind': 'TRANSFER',
      'status': 'POSTED',
      'store_id': fromStore,
      'to_store_id': toStore,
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
  /// refused, unless the owner undoes a give: then the hand-over and the move
  /// between the stores go back.
  Future<void> _recordTakeDelta(
    DatabaseExecutor txn, {
    required String picklistId,
    required Map<String, Object?> itemRow,
    required int oldTaken,
    required int newTaken,
    String? userId,
    bool undo = false,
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
    final deltaMilli =
        (part(newTaken) - part(oldTaken)) * (undo ? -1 : 1);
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
    final givenBy = userId ?? header.first['created_by'] as String;
    final pickupId = const Uuid().v4();
    await txn.insert('sale_pickups', {
      'id': pickupId,
      'sale_id': line['sale_id'],
      'sale_item_id': saleItemId,
      'kind': undo ? 'UNDO_PICKUP' : 'PICKUP',
      'quantity_milliunits': deltaMilli,
      'created_by': givenBy,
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
        createdBy: givenBy,
        qtyMilli: deltaMilli,
        undo: undo,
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

  /// Queues one line item alongside its header. A give or its undo also says
  /// how much it changed, so the server adds up what two devices gave instead
  /// of keeping the last one.
  static Future<void> _enqueueItem(
    DatabaseExecutor txn,
    String itemId, {
    int? given,
    int undone = 0,
  }) async {
    final rows = await txn.query(
      'picklist_items',
      where: 'id = ?',
      whereArgs: [itemId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.picklistItem,
      entityId: itemId,
      payload: {
        SyncEntities.payloadKeys[SyncEntities.picklistItem]!:
            SyncOutbox.timestampsToUtc(rows.first),
        if (given != null)
          'give': {'id': const Uuid().v4(), 'qty': given, 'undone': undone},
      },
    );
  }
}
