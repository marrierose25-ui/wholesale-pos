import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.documentsPath);

  final String documentsPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;
}

void main() {
  late Directory tempDir;
  const ownerId = 'owner-1';

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('shop_profile_backup_');
    PathProviderPlatform.instance = _FakePathProvider(tempDir.path);
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // Windows can hold a handle briefly.
    }
  });

  Future<void> seedOwner(Database db) async {
    await db.insert('users', {
      'id': ownerId,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  test('shop profile survives an export and restore round trip', () async {
    final source = await LocalDatabase.openInMemory();
    final exportPath = await () async {
      try {
        await seedOwner(source);
        await SqfliteShopProfileRepository(source).save(
          ShopProfile(
            name: 'Abebe Shop',
            phone: '+251911000111',
            address: 'Addis Ababa',
            tin: '0012345',
            footerNote: 'Thank you',
            updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
          ),
          userId: ownerId,
        );
        return await DataExporter.exportToJson(
          source,
          requestingUserId: ownerId,
        );
      } finally {
        await source.close();
      }
    }();

    final exported = jsonDecode(await File(exportPath).readAsString()) as Map;
    expect(exported['shop_profile'], hasLength(1));

    final target = await LocalDatabase.openInMemory();
    try {
      await seedOwner(target);
      await DataImporter.importFromJson(
        target,
        exportPath,
        requestingUserId: ownerId,
      );
      final restored = await SqfliteShopProfileRepository(target).get();
      expect(restored, isNotNull);
      expect(restored!.name, 'Abebe Shop');
      expect(restored.phone, '+251911000111');
      expect(restored.address, 'Addis Ababa');
      expect(restored.tin, '0012345');
      expect(restored.footerNote, 'Thank you');
    } finally {
      await target.close();
    }
    // Keep p used on all platforms.
    expect(p.basename(exportPath), endsWith('.json'));
  });
}
