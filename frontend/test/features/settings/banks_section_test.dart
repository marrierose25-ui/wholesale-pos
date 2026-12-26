import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/core/backend/native_backend.dart';
import 'package:wholesale_pos_app/core/payments/bank_picker.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/settings/banks_section.dart';
import 'package:wholesale_pos_app/features/settings/shop_details_section.dart';

/// The owner writes the banks in Settings; every payment window reads them.
void main() {
  late Database db;
  late NativeBackend backend;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    await db.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': DateTime.now().toIso8601String(),
    });
    backend = NativeBackend(db: db, deviceId: 'device-1');
  });
  tearDown(() => db.close());

  for (final width in [320.0, 1280.0]) {
    testWidgets('banks are added and removed at $width wide', (tester) async {
      tester.view.physicalSize = Size(width, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.runAsync(() async {
        Future<void> frames([int n = 15]) async {
          for (var i = 0; i < n; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
            await tester.pump(const Duration(milliseconds: 60));
          }
        }

        Future<void> show(Widget section) async {
          await tester.pumpWidget(
            MaterialApp(
              key: UniqueKey(),
              theme: AppTheme.light(),
              home: Scaffold(body: SingleChildScrollView(child: section)),
            ),
          );
          await frames();
        }

        Future<void> add(String name) async {
          await tester.enterText(find.byKey(const Key('bank_name')), name);
          await frames(2);
          await tester.tap(find.byKey(const Key('bank_add')));
          // The result card closes by itself.
          await frames(60);
        }

        await backend.shopProfile.save(
          ShopProfile(name: 'Megazen', updatedAt: DateTime.now()),
          userId: 'owner',
        );
        await show(BanksSection(backend: backend, userId: 'owner'));
        await add(' CBE ');
        await add('Awash');
        expect(await bankListLoader!(), ['CBE', 'Awash']);
        // The same bank twice is refused, however it is written.
        await add('cbe');
        expect(await bankListLoader!(), ['CBE', 'Awash']);
        expect(tester.takeException(), isNull);

        await show(BanksSection(backend: backend, userId: 'owner'));
        await tester.tap(find.byTooltip('Remove CBE'));
        await frames();
        await tester.tap(find.text('Remove').last);
        await frames(60);
        expect(await bankListLoader!(), ['Awash']);
        expect((await backend.shopProfile.get())!.name, 'Megazen');

        // Saving the shop's other details keeps the banks.
        await show(ShopDetailsSection(backend: backend, userId: 'owner'));
        await tester.tap(find.text('Edit'));
        await frames();
        await tester.enterText(find.byType(TextField).first, 'Megazen 2');
        await frames(2);
        await tester.ensureVisible(find.text('Save').last);
        await tester.tap(find.text('Save').last);
        await frames(60);
        final saved = (await backend.shopProfile.get())!;
        expect(saved.name, 'Megazen 2');
        expect(saved.banks, ['Awash']);
      });
    });
  }
}
