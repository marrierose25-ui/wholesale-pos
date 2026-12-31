import 'feature_gate.dart';
import 'package:sqflite/sqflite.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../sync/sync_outbox.dart';

/// SQLite implementation of the owner-only shop profile.
class SqfliteShopProfileRepository implements ShopProfileRepository {
  final Database _db;

  SqfliteShopProfileRepository(this._db);

  @override
  Future<ShopProfile?> get() async {
    final rows = await _db.query(
      'shop_profile',
      where: "id = 'shop'",
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return ShopProfile.fromMap(Map<String, dynamic>.from(rows.first));
  }

  static String? _clean(String? value) {
    final trimmed = value?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  @override
  Future<void> save(ShopProfile profile, {required String userId}) async {
    await _db.transaction((txn) async {
      final now = DateTime.now().toIso8601String();
      final row = <String, Object?>{
        'id': 'shop',
        'name': _clean(profile.name),
        'phone': _clean(profile.phone),
        'address': _clean(profile.address),
        'tin': _clean(profile.tin),
        'footer_note': _clean(profile.footerNote),
        'logo_base64': _clean(profile.logoBase64),
        'banks': profile.toMap()['banks'],
        'updated_at': now,
        'updated_by': userId,
      };
      final stored = await txn.query(
        'shop_profile',
        where: "id = 'shop'",
        limit: 1,
      );
      final old = stored.firstOrNull ?? const <String, Object?>{};
      bool differs(String field) => (old[field] ?? '') != (row[field] ?? '');
      await requireActions(txn, userId, [
        if (differs('banks')) 'banks',
        if ([
          'name',
          'phone',
          'address',
          'tin',
          'footer_note',
          'logo_base64',
        ].any(differs))
          'shop_details',
      ]);
      await txn.insert(
        'shop_profile',
        row,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await SyncOutbox.upsertRow(
        txn,
        entityType: SyncEntities.shopProfile,
        entityId: 'shop',
        row: row,
      );
    });
  }
}
