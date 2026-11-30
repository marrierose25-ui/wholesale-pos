import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../api/cloud_api_client.dart';

Never _unsupported() => throw UnsupportedError(
      'Procurement writes sync through the offline outbox; '
      'direct cloud access is not supported.',
    );

/// Cloud [SupplierRepository] — unsupported until a pos-api action exists;
/// writes flow through the sync outbox like every other entity.
class CloudSupplierRepository implements SupplierRepository {
  CloudSupplierRepository(CloudApiClient api);
  @override
  Future<List<Supplier>> getSuppliers({String? query, bool includeArchived = true}) => _unsupported();
  @override
  Future<Supplier> getSupplier(String id) => _unsupported();
  @override
  Future<Supplier> createSupplier({required String name, String? contactPerson, String? phone, String? email, String? address, String? notes, required String userId}) => _unsupported();
  @override
  Future<Supplier> updateSupplier({required String id, String? name, String? contactPerson, String? phone, String? email, String? address, String? notes, required String userId}) => _unsupported();
  @override
  Future<void> archiveSupplier({required String id, required String userId}) => _unsupported();
  @override
  Future<void> unarchiveSupplier({required String id, required String userId}) => _unsupported();
}
