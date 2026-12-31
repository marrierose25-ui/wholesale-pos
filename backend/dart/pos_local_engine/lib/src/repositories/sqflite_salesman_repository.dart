import 'feature_gate.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../sync/sync_outbox.dart';
import 'sqflite_shift_repository.dart';

/// SQLite [SalesmanRepository]. Every write checks the user's
/// rights and the rules inside its transaction and queues its outbox rows and
/// audit line there too. The bought price never enters an audit text.
class SqfliteSalesmanRepository implements SalesmanRepository {
  final Database _db;
  final SqfliteShiftRepository _shifts;
  SqfliteSalesmanRepository(this._db) : _shifts = SqfliteShiftRepository(_db);

  static const _giveRights = {
    'warehouse',
    'warehouse_fill',
    'bulk_orders_take',
  };

  static const _saleSql = '''
    SELECT s.*, i.name AS item_name, i.unit AS unit, c.name AS customer_name,
           u.username AS created_by_name
    FROM salesman_sales s
    JOIN salesman_items i ON i.id = s.item_id
    JOIN salesman_customers c ON c.id = s.customer_id
    LEFT JOIN users u ON u.id = s.created_by''';

  /// The owner, or an active person with one of the ticks [rights].
  Future<void> _require(
    DatabaseExecutor db,
    String userId,
    Set<String> rights,
  ) async {
    final rows = await db.query(
      'users',
      columns: ['role', 'permissions'],
      where: 'id = ? AND is_active = 1 AND deleted_at IS NULL',
      whereArgs: [userId],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('User not found.');
    if (rows.first['role'] == 'OWNER') return;
    final held = User.decodePermissions(rows.first['permissions']);
    if (!held.any(rights.contains)) {
      throw Exception('This account does not have access to Salesman.');
    }
  }

  @override
  Future<SalesmanBook> book({required String userId}) =>
      _db.transaction((txn) async {
        await _require(txn, userId, const {'salesman'});
        final user = (await rightsUser(txn, userId))!;
        // Bought prices: the owner, or profit and the items right together.
        final costs =
            user.role == 'OWNER' ||
            (user.permissions.contains('cost_profit') &&
                user.permissions.contains('salesman_items:yes'));
        return SalesmanBook.fromRows({
          'items': await txn.query(
            'salesman_items',
            orderBy: 'came_at DESC, id',
          ),
          'customers': await txn.query(
            'salesman_customers',
            orderBy: 'name COLLATE NOCASE',
          ),
          'sales': await txn.rawQuery('$_saleSql ORDER BY s.created_at DESC'),
          'payments': await txn.rawQuery(
            'SELECT p.*, u.username AS created_by_name '
            'FROM salesman_payments p LEFT JOIN users u ON u.id = p.created_by '
            'ORDER BY p.created_at',
          ),
          'returns': await txn.query(
            'salesman_returns',
            orderBy: 'created_at',
          ),
          'adjustments': await txn.query(
            'salesman_adjustments',
            orderBy: 'created_at DESC',
          ),
          if (costs) 'costs': await txn.query('salesman_item_costs'),
        });
      });

  @override
  Future<List<SalesmanSale>> toGive({required String userId}) async {
    await _require(_db, userId, _giveRights);
    final rows = await _db.rawQuery(
      '$_saleSql WHERE s.released_at IS NOT NULL AND s.given_at IS NULL '
      'AND s.cancelled_at IS NULL ORDER BY s.released_at',
    );
    return [for (final row in rows) SalesmanSale.fromMap(row)];
  }

  static String _now() => DateTime.now().toIso8601String();

  Future<void> _queue(
    Transaction txn,
    String entity,
    String table,
    String id,
    String userId,
  ) async {
    final row = await txn.query(table, where: 'id = ?', whereArgs: [id]);
    await SyncOutbox.upsert(
      txn,
      entityType: entity,
      entityId: id,
      payload: {
        SyncEntities.payloadKeys[entity]!: row.single,
        'actor_id': userId,
      },
    );
  }

  Future<void> _audit(
    Transaction txn,
    String userId,
    String action,
    String details,
  ) => txn.insert('audit_logs', {
    'id': const Uuid().v4(),
    'user_id': userId,
    'action': action,
    'details': details,
    'created_at': _now(),
  });

  Future<SalesmanItem> _item(Transaction txn, String id) async {
    final rows = await txn.query(
      'salesman_items',
      where: 'id = ?',
      whereArgs: [id],
    );
    if (rows.isEmpty) throw Exception('That item could not be found.');
    return SalesmanItem.fromMap(rows.single);
  }

  Future<SalesmanSale> _sale(Transaction txn, String id) async {
    final rows = await txn.rawQuery('$_saleSql WHERE s.id = ?', [id]);
    if (rows.isEmpty) throw Exception('That sale could not be found.');
    final paid = await txn.query(
      'salesman_payments',
      where: 'sale_id = ?',
      whereArgs: [id],
    );
    final returned = await txn.query(
      'salesman_returns',
      where: 'sale_id = ?',
      whereArgs: [id],
    );
    return SalesmanSale.fromMap(
      rows.single,
      payments: [for (final p in paid) SalesmanPayment.fromMap(p)],
      returns: [for (final r in returned) SalesmanReturn.fromMap(r)],
    );
  }

  /// What is left of an item, without the sale [exceptSaleId].
  Future<int> _left(
    Transaction txn,
    String itemId, {
    String exceptSaleId = '',
  }) async {
    final rows = await txn.rawQuery(
      '''
      SELECT i.quantity_milliunits
        + COALESCE((SELECT SUM(a.delta_milliunits) FROM salesman_adjustments a
            WHERE a.item_id = i.id), 0)
        - COALESCE((SELECT SUM(s.quantity_milliunits) FROM salesman_sales s
            WHERE s.item_id = i.id AND s.cancelled_at IS NULL AND s.id <> ?), 0)
        + COALESCE((SELECT SUM(b.quantity_milliunits) FROM salesman_returns b
            JOIN salesman_sales s ON s.id = b.sale_id
            WHERE s.item_id = i.id AND s.cancelled_at IS NULL AND s.id <> ?), 0)
        AS n
      FROM salesman_items i WHERE i.id = ?''',
      [exceptSaleId, exceptSaleId, itemId],
    );
    return (rows.single['n'] as num).toInt();
  }

  static String _label(SalesmanSale s) => '${s.numberLabel} for ${s.customerName}';

  static void _refuseClosed(SalesmanSale s) {
    if (s.isCancelled) throw Exception('This sale is cancelled.');
  }

  static Never _tooMuch(int left, String unit) => throw Exception(
    'Only ${MoneyUtils.milliunitsToString(left < 0 ? 0 : left)} $unit left.',
  );

  @override
  Future<String> saveItem({
    String? id,
    required String name,
    required String unit,
    required int? boughtPriceMinorUnits,
    required int sellingPriceMinorUnits,
    required int quantityMilliunits,
    required String userId,
  }) async {
    final typed = name.trim();
    final unitName = unit.trim();
    if (typed.isEmpty) throw Exception('Write the item name.');
    if (unitName.isEmpty) throw Exception('Write the unit.');
    if (quantityMilliunits <= 0) throw Exception('Write the quantity.');
    if (sellingPriceMinorUnits < 0 || (boughtPriceMinorUnits ?? 0) < 0) {
      throw Exception('A price cannot be below zero.');
    }
    if (id == null && boughtPriceMinorUnits == null) {
      throw Exception('Write the bought price.');
    }
    final itemId = id ?? const Uuid().v4();
    await _db.transaction((txn) async {
      await requireAction(txn, userId, 'salesman_items');
      final now = _now();
      final others = await txn.query(
        'salesman_items',
        columns: ['base_name', 'batch_no', 'name'],
        where: 'id <> ?',
        whereArgs: [itemId],
      );
      String label;
      if (id == null) {
        final next = SalesmanMath.nextBatch(typed, others);
        label = SalesmanMath.label(next.$1, next.$2);
        await txn.insert('salesman_items', {
          'id': itemId,
          'base_name': next.$1,
          'batch_no': next.$2,
          'name': label,
          'unit': unitName,
          'selling_price_minor_units': sellingPriceMinorUnits,
          'quantity_milliunits': quantityMilliunits,
          'came_at': now,
          'created_by': userId,
          'created_at': now,
          'updated_at': now,
        });
      } else {
        final old = await _item(txn, id);
        label = typed;
        if (others.any(
          (o) => (o['name'] as String).toLowerCase() == typed.toLowerCase(),
        )) {
          throw Exception('Another item has this name.');
        }
        final used = await txn.query(
          'salesman_sales',
          columns: ['id'],
          where: 'item_id = ?',
          whereArgs: [id],
          limit: 1,
        );
        if (used.isNotEmpty && unitName != old.unit) {
          throw Exception('The unit cannot change after a sale.');
        }
        if (await _left(txn, id) + quantityMilliunits - old.quantityMilliunits <
            0) {
          throw Exception('More than this quantity is already sold.');
        }
        await txn.update(
          'salesman_items',
          {
            'name': typed,
            'unit': unitName,
            'selling_price_minor_units': sellingPriceMinorUnits,
            'quantity_milliunits': quantityMilliunits,
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [id],
        );
      }
      await _queue(
        txn,
        SyncEntities.salesmanItem,
        'salesman_items',
        itemId,
        userId,
      );
      if (boughtPriceMinorUnits != null) {
        await txn.insert('salesman_item_costs', {
          'id': itemId,
          'bought_price_minor_units': boughtPriceMinorUnits,
          'updated_by': userId,
          'updated_at': now,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        await _queue(
          txn,
          SyncEntities.salesmanItemCost,
          'salesman_item_costs',
          itemId,
          userId,
        );
      }
      await _audit(
        txn,
        userId,
        id == null ? 'SALESMAN_ITEM_ADDED' : 'SALESMAN_ITEM_EDITED',
        '${id == null ? 'Added' : 'Edited'} $label: '
            '${MoneyUtils.milliunitsToString(quantityMilliunits)} $unitName at '
            '${MoneyUtils.formatBr(sellingPriceMinorUnits)}.',
      );
    });
    return itemId;
  }

  @override
  Future<void> adjustItem({
    required String itemId,
    required int deltaMilliunits,
    required String reason,
    required String userId,
  }) => _db.transaction((txn) async {
    await requireAction(txn, userId, 'salesman_items');
    final why = reason.trim();
    if (deltaMilliunits == 0) throw Exception('Write the quantity.');
    if (why.isEmpty) throw Exception('Write the reason.');
    final item = await _item(txn, itemId);
    final left = await _left(txn, itemId);
    if (deltaMilliunits < 0 && left + deltaMilliunits < 0) {
      _tooMuch(left, item.unit);
    }
    final id = const Uuid().v4();
    await txn.insert('salesman_adjustments', {
      'id': id,
      'item_id': itemId,
      'delta_milliunits': deltaMilliunits,
      'reason': why,
      'created_by': userId,
      'created_at': _now(),
    });
    await _queue(
      txn,
      SyncEntities.salesmanAdjustment,
      'salesman_adjustments',
      id,
      userId,
    );
    await _audit(
      txn,
      userId,
      'SALESMAN_ITEM_ADJUSTED',
      '${deltaMilliunits > 0 ? 'Added' : 'Took off'} '
          '${MoneyUtils.milliunitsToString(deltaMilliunits.abs())} ${item.unit} '
          'of ${item.name}. Reason: $why',
    );
  });

  Future<String> _customer(Transaction txn, String name, String userId) async {
    final typed = name.trim();
    if (typed.isEmpty) throw Exception('Choose the customer.');
    // Not SQL lower(): it leaves letters outside ASCII alone.
    for (final row in await txn.query('salesman_customers')) {
      if ((row['name'] as String).toLowerCase() == typed.toLowerCase()) {
        return row['id'] as String;
      }
    }
    final id = const Uuid().v4();
    final now = _now();
    await txn.insert('salesman_customers', {
      'id': id,
      'name': typed,
      'created_by': userId,
      'created_at': now,
      'updated_at': now,
    });
    await _queue(
      txn,
      SyncEntities.salesmanCustomer,
      'salesman_customers',
      id,
      userId,
    );
    return id;
  }

  @override
  Future<String> saveSale({
    String? saleId,
    required String itemId,
    required String customerName,
    required int quantityMilliunits,
    required int unitPriceMinorUnits,
    required String userId,
  }) async {
    final id = saleId ?? const Uuid().v4();
    await _db.transaction((txn) async {
      await requireAction(
        txn,
        userId,
        saleId == null ? 'salesman_sell' : 'salesman_edit',
      );
      if (quantityMilliunits <= 0) throw Exception('Write the quantity.');
      if (unitPriceMinorUnits < 0) {
        throw Exception('A price cannot be below zero.');
      }
      final now = _now();
      final old = saleId == null ? null : await _sale(txn, saleId);
      if (old != null) {
        _refuseClosed(old);
        if (old.givenAt != null) {
          throw Exception('The goods are already given.');
        }
        final total = SalesmanMath.amount(
          quantityMilliunits,
          unitPriceMinorUnits,
        );
        final paid = old.paid + old.waiting;
        if (total < paid) {
          throw Exception(
            '${MoneyUtils.formatBr(paid)} is already paid. '
            'The total cannot be less.',
          );
        }
      }
      final item = await _item(txn, old?.itemId ?? itemId);
      final left = await _left(txn, item.id, exceptSaleId: id);
      if (quantityMilliunits > left) _tooMuch(left, item.unit);
      final values = {
        'customer_id': await _customer(txn, customerName, userId),
        'quantity_milliunits': quantityMilliunits,
        'unit_price_minor_units': unitPriceMinorUnits,
        'updated_at': now,
      };
      if (old == null) {
        final next = await txn.rawQuery(
          'SELECT COALESCE(MAX(sale_no), 0) + 1 AS n FROM salesman_sales',
        );
        await txn.insert('salesman_sales', {
          'id': id,
          'sale_no': next.single['n'],
          'item_id': item.id,
          ...values,
          'created_by': userId,
          'created_at': now,
        });
      } else {
        await txn.update(
          'salesman_sales',
          values,
          where: 'id = ?',
          whereArgs: [id],
        );
      }
      await _queue(
        txn,
        SyncEntities.salesmanSale,
        'salesman_sales',
        id,
        userId,
      );
      final sale = await _sale(txn, id);
      await _audit(
        txn,
        userId,
        old == null ? 'SALESMAN_SALE_ADDED' : 'SALESMAN_SALE_EDITED',
        '${old == null ? 'Added' : 'Edited'} ${_label(sale)}: '
            '${MoneyUtils.milliunitsToString(quantityMilliunits)} ${item.unit} of '
            '${item.name}, total ${MoneyUtils.formatBr(sale.total)}.',
      );
    });
    return id;
  }

  /// One step of a sale: [check] refuses, then `<step>_at` / `<step>_by`.
  Future<void> _step(
    String saleId,
    String userId, {
    required String step,
    required String action,
    required String verb,
    String? right,
    Set<String>? rights,
    required void Function(SalesmanSale sale) check,
  }) => _db.transaction((txn) async {
    right == null
        ? await _require(txn, userId, rights!)
        : await requireAction(txn, userId, right);
    final sale = await _sale(txn, saleId);
    _refuseClosed(sale);
    check(sale);
    final now = _now();
    await txn.update(
      'salesman_sales',
      {'${step}_at': now, '${step}_by': userId, 'updated_at': now},
      where: 'id = ?',
      whereArgs: [saleId],
    );
    await _queue(
      txn,
      SyncEntities.salesmanSale,
      'salesman_sales',
      saleId,
      userId,
    );
    await _audit(
      txn,
      userId,
      action,
      '$verb ${_label(sale)}: '
      '${MoneyUtils.milliunitsToString(sale.quantityMilliunits)} ${sale.unit} of '
      '${sale.itemName}.',
    );
  });

  @override
  Future<void> release(String saleId, {required String userId}) => _step(
    saleId,
    userId,
    step: 'released',
    action: 'SALESMAN_SALE_RELEASED',
    verb: 'Released',
    right: 'salesman_sell',
    check: (s) {
      if (s.releasedAt != null) throw Exception('Already released.');
    },
  );

  @override
  Future<void> give(String saleId, {required String userId}) => _step(
    saleId,
    userId,
    step: 'given',
    action: 'SALESMAN_SALE_GIVEN',
    verb: 'Gave',
    rights: _giveRights,
    check: (s) {
      if (s.releasedAt == null) throw Exception('This sale is not released.');
      if (s.givenAt != null) throw Exception('The goods are already given.');
    },
  );

  @override
  Future<void> undoGive(String saleId, {required String userId}) =>
      _db.transaction((txn) async {
        await requireAction(txn, userId, 'give_undo');
        final sale = await _sale(txn, saleId);
        _refuseClosed(sale);
        if (sale.givenAt == null) {
          throw Exception('The goods are not given yet.');
        }
        final returned = await txn.query(
          'salesman_returns',
          columns: ['id'],
          where: 'sale_id = ?',
          whereArgs: [saleId],
          limit: 1,
        );
        if (returned.isNotEmpty) {
          throw Exception('Some of these goods came back already.');
        }
        final now = _now();
        await txn.update(
          'salesman_sales',
          {
            'given_at': null,
            'given_by': null,
            'give_undone_at': now,
            'give_undone_by': userId,
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [saleId],
        );
        await _queue(
          txn,
          SyncEntities.salesmanSale,
          'salesman_sales',
          saleId,
          userId,
        );
        await _audit(
          txn,
          userId,
          'SALESMAN_GIVE_UNDONE',
          'Undid giving ${_label(sale)}: '
          '${MoneyUtils.milliunitsToString(sale.quantityMilliunits)} '
          '${sale.unit} of ${sale.itemName}.',
        );
      });

  /// The cash part of [total] for [way], as the server's pos_refund_cash:
  /// null for a way that is not cash, bank or both.
  static int? _refundCash(RefundWay way, int total) => switch (way.method) {
    'CASH' => total,
    'BANK' => 0,
    'BOTH' => way.cashMinor.clamp(0, total),
    _ => null,
  };

  /// The bank's name as pos_bank_name keeps it.
  static String? _bankName(String? name) {
    final trimmed = name?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed.substring(0, trimmed.length < 60 ? trimmed.length : 60);
  }

  /// What payments that count brought, the server's pos_salesman_owed part.
  Future<int> _paidCounting(Transaction txn, String saleId) async {
    final rows = await txn.rawQuery(
      "SELECT COALESCE(SUM(amount_minor_units), 0) AS n FROM salesman_payments "
      "WHERE sale_id = ? AND COALESCE(status, 'APPROVED') = 'APPROVED'",
      [saleId],
    );
    return (rows.single['n'] as num).toInt();
  }

  @override
  Future<void> cancel(
    String saleId, {
    RefundWay? refund,
    required String userId,
  }) => _db.transaction(
    (txn) => _shifts.keepDrawer(txn, () async {
      await requireAction(txn, userId, 'salesman_cancel');
      final sale = await _sale(txn, saleId);
      _refuseClosed(sale);
      if (sale.givenAt != null) {
        throw Exception('The goods are already given.');
      }
      final values = <String, Object?>{
        'cancelled_at': _now(),
        'cancelled_by': userId,
        'updated_at': _now(),
      };
      if (refund != null) {
        final paid = await _paidCounting(txn, saleId);
        final cash = _refundCash(refund, paid);
        if (cash == null) {
          throw Exception('Choose how to give the money back.');
        }
        if (cash > 0) await _openShift(txn);
        values['refund_cash_minor_units'] = cash;
        values['refund_bank_minor_units'] = paid - cash;
        values['refund_bank_name'] = paid > cash
            ? _bankName(refund.bankName)
            : null;
      }
      await txn.update(
        'salesman_sales',
        values,
        where: 'id = ?',
        whereArgs: [saleId],
      );
      await _queue(
        txn,
        SyncEntities.salesmanSale,
        'salesman_sales',
        saleId,
        userId,
      );
      await _audit(
        txn,
        userId,
        'SALESMAN_SALE_CANCELLED',
        'Cancelled ${_label(sale)}: '
        '${MoneyUtils.milliunitsToString(sale.quantityMilliunits)} ${sale.unit} of '
        '${sale.itemName}.',
      );
    }),
  );

  @override
  Future<void> undoPayment(
    SalesmanPayment payment, {
    required String userId,
  }) => _db.transaction(
    (txn) => _shifts.keepDrawer(txn, () async {
      await requireAction(txn, userId, 'salesman_undo');
      final rows = await txn.query(
        'salesman_payments',
        where: 'id = ?',
        whereArgs: [payment.id],
      );
      if (rows.isEmpty) {
        throw Exception('That payment could not be found.');
      }
      final p = SalesmanPayment.fromMap(rows.single);
      if (p.undoneAt != null || !(p.status == null || p.status == 'APPROVED')) {
        throw Exception('Only a payment that counts can be undone.');
      }
      final sale = await _sale(txn, p.saleId);
      _refuseClosed(sale);
      // A return that already gave this money back needs it to stay.
      final back = await txn.rawQuery(
        'SELECT COALESCE(SUM(cash_minor_units + bank_minor_units), 0) AS n '
        'FROM salesman_returns WHERE sale_id = ?',
        [p.saleId],
      );
      final others = await txn.rawQuery(
        "SELECT COALESCE(SUM(amount_minor_units), 0) AS n FROM salesman_payments "
        "WHERE sale_id = ? AND id <> ? AND COALESCE(status, 'APPROVED') = 'APPROVED'",
        [p.saleId, p.id],
      );
      if ((back.single['n'] as num) > (others.single['n'] as num)) {
        throw Exception('Money was already given back on this sale.');
      }
      await txn.update(
        'salesman_payments',
        {'status': 'REJECTED', 'undone_at': _now(), 'undone_by': userId},
        where: 'id = ?',
        whereArgs: [p.id],
      );
      await _queue(
        txn,
        SyncEntities.salesmanPayment,
        'salesman_payments',
        p.id,
        userId,
      );
      await _audit(
        txn,
        userId,
        'SALESMAN_PAYMENT_UNDONE',
        'Undid ${MoneyUtils.formatBr(p.amountMinorUnits)} on ${_label(sale)}.',
      );
    }),
  );

  @override
  Future<void> returnGoods(
    String saleId, {
    required int quantityMilliunits,
    required String reason,
    RefundWay? refund,
    required String userId,
  }) => _db.transaction(
    (txn) => _shifts.keepDrawer(txn, () async {
      await requireAction(txn, userId, 'salesman_undo');
      final sale = await _sale(txn, saleId);
      _refuseClosed(sale);
      sale.checkReturn(quantityMilliunits, reason);
      final back = sale.refundForReturn(quantityMilliunits);
      var cash = 0;
      var bank = 0;
      String? bankName;
      if (back > 0) {
        final way = refund == null ? null : _refundCash(refund, back);
        if (way == null) {
          throw Exception('Choose how to give the money back.');
        }
        cash = way;
        bank = back - way;
        bankName = bank > 0 ? _bankName(refund!.bankName) : null;
        if (cash > 0) await _openShift(txn);
      }
      final id = const Uuid().v4();
      await txn.insert('salesman_returns', {
        'id': id,
        'sale_id': saleId,
        'quantity_milliunits': quantityMilliunits,
        'cash_minor_units': cash,
        'bank_minor_units': bank,
        'bank_name': bankName,
        'reason': reason.trim(),
        'created_by': userId,
        'created_at': _now(),
      });
      await _queue(
        txn,
        SyncEntities.salesmanReturn,
        'salesman_returns',
        id,
        userId,
      );
      await _audit(
        txn,
        userId,
        'SALESMAN_GOODS_RETURNED',
        'Took back ${MoneyUtils.milliunitsToString(quantityMilliunits)} '
        '${sale.unit} on ${_label(sale)}.'
        '${back > 0 ? ' Gave back ${MoneyUtils.formatBr(back)}.' : ''}',
      );
    }),
  );

  @override
  Future<void> pay(
    String saleId, {
    required int cashMinor,
    required int bankMinor,
    String? bankName,
    required String userId,
  }) => _db.transaction((txn) async {
    await requireAction(txn, userId, 'salesman_paid', askIsEnough: true);
    // Who may mark it paid pays at once; who may ask waits for a yes.
    final owner =
        may((await rightsUser(txn, userId))!, 'salesman_paid') == Right.yes;
    final sale = await _sale(txn, saleId);
    _refuseClosed(sale);
    if (cashMinor < 0 || bankMinor < 0 || cashMinor + bankMinor == 0) {
      throw Exception('Write the amount.');
    }
    if (cashMinor + bankMinor > sale.payable) _tooMuchMoney(sale.payable);
    final shift = owner && cashMinor > 0 ? await _openShift(txn) : null;
    for (final (method, amount) in [('CASH', cashMinor), ('BANK', bankMinor)]) {
      if (amount == 0) continue;
      final id = const Uuid().v4();
      await txn.insert('salesman_payments', {
        'id': id,
        'sale_id': saleId,
        'method': method,
        'amount_minor_units': amount,
        'bank_name': method == 'BANK' ? bankName : null,
        'status': owner ? null : 'PENDING',
        'shift_id': method == 'CASH' ? shift : null,
        'created_by': userId,
        'created_at': _now(),
      });
      await _queue(
        txn,
        SyncEntities.salesmanPayment,
        'salesman_payments',
        id,
        userId,
      );
    }
    await _audit(
      txn,
      userId,
      owner ? 'SALESMAN_SALE_PAID' : 'SALESMAN_PAYMENT_ASKED',
      '${owner ? 'Paid' : 'Asked to add'} ${MoneyUtils.formatBr(cashMinor + bankMinor)} on ${_label(sale)}.',
    );
  });

  static Never _tooMuchMoney(int payable) => throw Exception(
    'Only ${MoneyUtils.formatBr(payable < 0 ? 0 : payable)} is not paid.',
  );

  /// The drawer that takes the cash.
  Future<String> _openShift(Transaction txn) async {
    final rows = await txn.query(
      'shifts',
      columns: ['id'],
      where: "status = 'OPEN'",
      limit: 1,
    );
    if (rows.isEmpty) {
      throw Exception('Open the Register once first: the cash goes into it.');
    }
    return rows.single['id'] as String;
  }

  @override
  Future<void> approvePayment(
    SalesmanPayment payment, {
    required String userId,
  }) => _decide(payment, userId, approve: true);

  @override
  Future<void> rejectPayment(
    SalesmanPayment payment, {
    required String userId,
  }) => _decide(payment, userId, approve: false);

  Future<void> _decide(
    SalesmanPayment payment,
    String userId, {
    required bool approve,
  }) => _db.transaction((txn) async {
    final row = await txn.query(
      'salesman_payments',
      columns: ['created_by'],
      where: 'id = ?',
      whereArgs: [payment.id],
      limit: 1,
    );
    await requireDecision(
      txn,
      userId,
      'salesman_paid',
      requestedBy: approve ? (row.firstOrNull?['created_by'] as String?) : null,
    );
    final sale = await _sale(txn, payment.saleId);
    _refuseClosed(sale);
    final asked = sale.waitingPayments
        .where((p) => p.id == payment.id)
        .firstOrNull;
    if (asked == null) throw Exception('This payment is already decided.');
    if (approve && asked.amountMinorUnits > sale.remaining) {
      _tooMuchMoney(sale.remaining);
    }
    await txn.update(
      'salesman_payments',
      {
        'status': approve ? 'APPROVED' : 'REJECTED',
        'decided_by': userId,
        'decided_at': _now(),
        if (approve && asked.method == 'CASH') 'shift_id': await _openShift(txn),
      },
      where: 'id = ?',
      whereArgs: [asked.id],
    );
    await _queue(
      txn,
      SyncEntities.salesmanPayment,
      'salesman_payments',
      asked.id,
      userId,
    );
    await _audit(
      txn,
      userId,
      approve ? 'SALESMAN_PAYMENT_APPROVED' : 'SALESMAN_PAYMENT_REJECTED',
      '${approve ? 'Approved' : 'Rejected'} '
          '${MoneyUtils.formatBr(asked.amountMinorUnits)} on ${_label(sale)}.',
    );
  });

  /// Called on a syncing device when someone who is not an owner signs in: the
  /// bought prices leave this device, except those still waiting to be sent.
  /// Returns how many left.
  Future<int> forgetCosts() => _db.rawDelete(
    '''
    DELETE FROM salesman_item_costs WHERE id NOT IN (
      SELECT entity_id FROM sync_outbox
      WHERE entity_type = ? AND synced_at IS NULL)''',
    [SyncEntities.salesmanItemCost],
  );
}
