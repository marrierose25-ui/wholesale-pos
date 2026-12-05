import 'package:pos_core/inventory.dart';

/// Supplier directory: create, edit, search, archive. Offline-first and
/// tenant-scoped like every other repository. Archiving never deletes —
/// purchase orders and receipts keep their supplier reference.
abstract class SupplierRepository {
  /// All live suppliers, archived included, ordered by name.
  Future<List<Supplier>> getSuppliers({String? query, bool includeArchived = true});

  Future<Supplier> getSupplier(String id);

  /// Creates a supplier. [name] is required and trimmed; duplicate live
  /// names are rejected.
  Future<Supplier> createSupplier({
    required String name,
    String? contactPerson,
    String? phone,
    String? email,
    String? address,
    String? notes,
    required String userId,
  });

  /// Edits a live supplier's fields. Archived suppliers cannot be edited.
  Future<Supplier> updateSupplier({
    required String id,
    String? name,
    String? contactPerson,
    String? phone,
    String? email,
    String? address,
    String? notes,
    required String userId,
  });

  /// Archives a supplier: it disappears from new-order pickers but every
  /// existing order and receipt still resolves it.
  Future<void> archiveSupplier({required String id, required String userId});

  /// Restores an archived supplier.
  Future<void> unarchiveSupplier({required String id, required String userId});
}
