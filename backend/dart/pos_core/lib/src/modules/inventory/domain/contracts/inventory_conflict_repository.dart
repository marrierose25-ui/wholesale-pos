import '../entities/inventory_sync_conflict.dart';

abstract interface class InventoryConflictRepository {
  bool get requiresOwnerAuthentication;

  Future<void> authenticateOwner({
    required String username,
    required String password,
  });

  Future<List<InventorySyncConflict>> listConflicts({String status = 'OPEN'});

  /// Acknowledges the discrepancy without changing stock or rewriting the
  /// rejected movement as applied. The note remains in the audit record.
  Future<void> resolveConflict({
    required String conflictId,
    required int countedOnHandMilliunits,
    required String note,
  });
}
