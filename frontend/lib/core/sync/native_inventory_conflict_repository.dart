import 'package:pos_cloud_engine/pos_cloud_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// Native tills use SQLite for stock but the authenticated pos-api for their
/// owner-only conflict queue. No service-role credential is stored locally.
class NativeInventoryConflictRepository implements InventoryConflictRepository {
  final Database db;
  final String apiUrl;
  final String deviceId;
  CloudApiClient? _api;

  NativeInventoryConflictRepository({
    required this.db,
    required this.apiUrl,
    required this.deviceId,
  });

  Future<CloudApiClient> _client() async {
    if (apiUrl.isEmpty) {
      throw Exception('Cloud inventory conflict review is not configured.');
    }
    if (_api != null) return _api!;
    final code = await LocalDatabase.getSetting(
      db,
      DeviceActivation.activationCodeKey,
    );
    if (code == null || code.isEmpty) {
      throw Exception('This device has not been activated for cloud sync.');
    }
    _api = CloudApiClient(url: apiUrl, activationCode: code, deviceId: deviceId);
    return _api!;
  }

  @override
  bool get requiresOwnerAuthentication => _api?.isSignedIn != true;

  @override
  Future<void> authenticateOwner({
    required String username,
    required String password,
  }) async {
    final api = await _client();
    if (api.isSignedIn) return;
    final result = await api.call('login', {
      'activation_code': api.activationCode,
      'username': PhoneNumber.loginIdentifier(username),
      'password': password,
    });
    final token = result['token'];
    if (token is! String || token.isEmpty) {
      throw CloudApiException('Cloud owner sign-in did not return a session.');
    }
    api.token = token;
  }

  @override
  Future<List<InventorySyncConflict>> listConflicts({
    String status = 'OPEN',
  }) async {
    final result = await (await _client()).call('list_inventory_conflicts', {
      'status': status,
      'limit': 200,
    });
    return [
      for (final row in (result['conflicts'] as List? ?? const []))
        InventorySyncConflict.fromMap(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  Future<void> resolveConflict({
    required String conflictId,
    required int countedOnHandMilliunits,
    required String note,
  }) async {
    await (await _client()).call('resolve_inventory_conflict', {
      'conflict_id': conflictId,
      'counted_on_hand_milliunits': countedOnHandMilliunits,
      'note': note,
    });
  }
}
