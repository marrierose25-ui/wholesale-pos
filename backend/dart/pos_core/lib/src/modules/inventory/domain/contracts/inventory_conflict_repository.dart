import '../entities/inventory_sync_conflict.dart';

abstract interface class InventoryConflictRepository {
  bool get requiresOwnerAuthentication;

  Future<void> authenticateOwner({
    required String username,
    required String password,
  });

  Future<List<InventorySyncConflict>> listConflicts({String status = 'OPEN'});

  /// Reconciles the conflict to a physical stock count. The server writes a
  /// separate audited adjustment; the rejected sale movement remains rejected.
  Future<void> resolveConflict({
    required String conflictId,
    required int countedOnHandMilliunits,
    required String note,
  });
}
