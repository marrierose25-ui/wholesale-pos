import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../sync/sync_outbox.dart';
import 'feature_gate.dart';
import 'stock_posting.dart';

/// SQLite [SupplierRepository]. Every write is one transaction with its
/// audit row and outbox entry; archive is a tombstone (`archived_at`),
/// never a delete, so purchase history keeps resolving the supplier.
class SqfliteSupplierRepository implements SupplierRepository {
  final Database _db;

  SqfliteSupplierRepository(this._db);

  static const _uuid = Uuid();
  final StockPosting _posting = StockPosting(_uuid);

  static const _columns =
      'id, name, contact_person, phone, email, address, notes, '
      'archived_at, created_by, created_at, updated_at';

  @override
  Future<List<Supplier>> getSuppliers({
    String? query,
    bool includeArchived = true,
  }) async {
    final where = <String>[];
    final args = <Object?>[];
    if (!includeArchived) where.add('archived_at IS NULL');
    if (query != null && query.trim().isNotEmpty) {
      where.add('(name LIKE ? OR phone LIKE ? OR contact_person LIKE ?)');
      final q = '%${query.trim()}%';
      args.addAll([q, q, q]);
    }
    final rows = await _db.query(
      'suppliers',
      columns: _columns.split(', '),
      where: where.isEmpty ? null : where.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'name COLLATE NOCASE ASC',
    );
    return rows.map(Supplier.fromMap).toList();
  }

  @override
  Future<Supplier> getSupplier(String id) async {
    final rows = await _db.query(
      'suppliers',
      columns: _columns.split(', '),
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('Supplier not found.');
    return Supplier.fromMap(rows.first);
  }

  @override
  Future<Supplier> createSupplier({
    required String name,
    String? contactPerson,
    String? phone,
    String? email,
    String? address,
    String? notes,
    required String userId,
  }) async {
    final clean = name.trim();
    if (clean.isEmpty) throw Exception('Supplier name is required.');
    return _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');
      final dup = await txn.query(
        'suppliers',
        columns: ['id'],
        where: 'LOWER(TRIM(name)) = LOWER(?)',
        whereArgs: [clean],
        limit: 1,
      );
      if (dup.isNotEmpty) {
        throw Exception('A supplier with that name already exists.');
      }
      final now = DateTime.now().toIso8601String();
      final id = _uuid.v4();
      await txn.insert('suppliers', {
        'id': id,
        'name': clean,
        'contact_person': _blankToNull(contactPerson),
        'phone': _blankToNull(phone),
        'email': _blankToNull(email),
        'address': _blankToNull(address),
        'notes': _blankToNull(notes),
        'archived_at': null,
        'created_by': userId,
        'created_at': now,
        'updated_at': now,
      });
      await _posting.audit(txn, userId, 'SUPPLIER_CREATED', 'supplier $id $clean');
      await _enqueue(txn, id);
      return _requireSupplier(txn, id);
    });
  }

  @override
  Future<Supplier> updateSupplier({
    required String id,
    String? name,
    String? contactPerson,
    String? phone,
    String? email,
    String? address,
    String? notes,
    required String userId,
  }) async {
    return _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');
      final current = await _requireSupplier(txn, id);
      if (current.isArchived) {
        throw Exception('Archived suppliers cannot be edited.');
      }
      final clean = name?.trim();
      if (clean != null && clean.isEmpty) {
        throw Exception('Supplier name is required.');
      }
      if (clean != null) {
        final dup = await txn.query(
          'suppliers',
          columns: ['id'],
          where: 'LOWER(TRIM(name)) = LOWER(?) AND id != ?',
          whereArgs: [clean, id],
          limit: 1,
        );
        if (dup.isNotEmpty) {
          throw Exception('A supplier with that name already exists.');
        }
      }
      await txn.update(
        'suppliers',
        {
          if (clean != null) 'name': clean,
          'contact_person': _blankToNull(contactPerson),
          'phone': _blankToNull(phone),
          'email': _blankToNull(email),
          'address': _blankToNull(address),
          'notes': _blankToNull(notes),
          'updated_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      await _posting.audit(txn, userId, 'SUPPLIER_UPDATED', 'supplier $id');
      await _enqueue(txn, id);
      return _requireSupplier(txn, id);
    });
  }

  @override
  Future<void> archiveSupplier({
    required String id,
    required String userId,
  }) =>
      _setArchived(id, userId, archived: true);

  @override
  Future<void> unarchiveSupplier({
    required String id,
    required String userId,
  }) =>
      _setArchived(id, userId, archived: false);

  Future<void> _setArchived(
    String id,
    String userId, {
    required bool archived,
  }) async {
    await _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');
      await _requireSupplier(txn, id);
      await txn.update(
        'suppliers',
        {
          'archived_at': archived ? DateTime.now().toIso8601String() : null,
          'updated_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      await _posting.audit(
        txn,
        userId,
        archived ? 'SUPPLIER_ARCHIVED' : 'SUPPLIER_UNARCHIVED',
        'supplier $id',
      );
      await _enqueue(txn, id);
    });
  }

  Future<Supplier> _requireSupplier(
    DatabaseExecutor txn,
    String id,
  ) async {
    final rows = await txn.query(
      'suppliers',
      columns: _columns.split(', '),
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('Supplier not found.');
    return Supplier.fromMap(rows.first);
  }

  static String? _blankToNull(String? v) {
    final t = v?.trim();
    return (t == null || t.isEmpty) ? null : t;
  }

  /// Queues the supplier aggregate (single row) for sync.
  Future<void> _enqueue(DatabaseExecutor txn, String supplierId) async {
    final rows = await txn.query(
      'suppliers',
      where: 'id = ?',
      whereArgs: [supplierId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.supplier,
      entityId: supplierId,
      payload: {'supplier': rows.first},
    );
  }
}
