import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../api/cloud_api_client.dart';
import '../../mapping/procurement_json.dart';

/// Cloud [SupplierRepository] for the browser build (owner decision
/// 2026-12-13: the web does what the app does). pos-api's supplier actions
/// call `pos_web_save_supplier` / `pos_web_set_supplier_archived`, which
/// hold the native rules (unique name, no edits while archived). The acting
/// user comes from the signed session, so `userId` is not sent.
class CloudSupplierRepository implements SupplierRepository {
  CloudSupplierRepository(this._api);

  final CloudApiClient _api;

  @override
  Future<List<Supplier>> getSuppliers({
    String? query,
    bool includeArchived = true,
  }) async {
    final res = await _api.call('list_suppliers', {
      if (query != null && query.trim().isNotEmpty) 'query': query.trim(),
      'include_archived': includeArchived,
    });
    return [for (final r in rows(res['suppliers'])) supplierFrom(r)];
  }

  @override
  Future<Supplier> getSupplier(String id) async {
    final res = await _api.call('get_supplier', {'id': id});
    return supplierFrom(res['supplier']);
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
    if (name.trim().isEmpty) throw Exception('Supplier name is required.');
    final res = await _api.call('save_supplier', {
      'supplier': {
        'name': name.trim(),
        'contact_person': contactPerson,
        'phone': phone,
        'email': email,
        'address': address,
        'notes': notes,
      },
    });
    return supplierFrom(res['supplier']);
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
    if (name != null && name.trim().isEmpty) {
      throw Exception('Supplier name is required.');
    }
    // Same as the native update: contact fields are restated (null clears
    // them); the name only changes when given.
    final res = await _api.call('save_supplier', {
      'id': id,
      'supplier': {
        if (name != null) 'name': name.trim(),
        'contact_person': contactPerson,
        'phone': phone,
        'email': email,
        'address': address,
        'notes': notes,
      },
    });
    return supplierFrom(res['supplier']);
  }

  @override
  Future<void> archiveSupplier({
    required String id,
    required String userId,
  }) async {
    await _api.call('set_supplier_archived', {'id': id, 'archived': true});
  }

  @override
  Future<void> unarchiveSupplier({
    required String id,
    required String userId,
  }) async {
    await _api.call('set_supplier_archived', {'id': id, 'archived': false});
  }
}
