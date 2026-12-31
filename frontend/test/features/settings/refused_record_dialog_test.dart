import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:wholesale_pos_app/core/backend/native_backend.dart';
import 'package:wholesale_pos_app/core/sync/sync_runtime.dart';
import 'package:wholesale_pos_app/core/sync/sync_service.dart';
import 'package:wholesale_pos_app/features/settings/settings_screen.dart';

import 'package:pos_core/pos_core.dart';

// Throwing a refused record away from Settings: it says what it will take back
// and asks before doing it.

class _HealthyBackend implements SyncBackend {
  @override
  bool get isConfigured => true;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) async => SyncPushOutcome.empty;

  @override
  Future<SyncPullResult> pull({
    Map<String, dynamic>? cursor,
    int limit = 1000,
    List<String>? tables,
  }) async => const SyncPullResult.empty();
}

void main() {
  const at = '2026-12-20T09:00:00.000000+00:00';
  const owner1 = 'owner-1';
  late Database db;
  late UserRepository repository;
  late SqfliteSaleRepository sales;

  final owner = User(
    id: owner1,
    username: '0700000001',
    passwordHash: 'x',
    salt: 'y',
    role: 'OWNER',
  );

  Future<void> sell(
    String id, {
    int takeNow = 4000,
    String method = 'CASH',
  }) => sales.saveSale(
    Sale(
      id: id,
      receiptNumber: 'REC-$id',
      cashierId: owner1,
      deviceId: 'd-1',
      shiftId: 'sh-1',
      customerId: 'cust-1',
      paymentMethod: method,
      subtotalMinorUnits: 200000,
      discountMinorUnits: 0,
      totalMinorUnits: 200000,
      amountPaidMinorUnits: 200000,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      collectLater: takeNow < 4000,
      items: [
        SaleItem(
          id: 'item-$id',
          saleId: id,
          productId: 'rice',
          stockStoreId: 'main',
          productNameSnapshot: 'Rice',
          unitPriceSnapshotMinorUnits: 50000,
          quantityText: '4',
          billingQuantityMilliunits: 4000,
          lineTotalMinorUnits: 200000,
          takeNowBillingMilliunits: takeNow,
        ),
      ],
      payments: [
        SalePayment(
          id: 'pay-$id',
          saleId: id,
          method: method,
          amountMinorUnits: 200000,
          createdAt: DateTime.now(),
        ),
      ],
    ),
  );

  Future<void> seed(Database db) async {
    await db.insert('users', {
      'id': owner1,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': at,
    });
    await db.insert('devices', {
      'id': 'd-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'sh-1',
      'cashier_id': owner1,
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': at,
    });
    await db.insert('stores', {
      'id': 'main',
      'name': 'Main',
      'pos_direct_deduction': 1,
      'auto_picklist': 1,
      'created_at': at,
      'updated_at': at,
    });
    await db.insert('products', {
      'id': 'rice',
      'name': 'Rice',
      'code': 'RC',
      'unit': 'kuntal',
      'selling_price_minor_units': 50000,
      'workers_price_minor_units': 1000,
      'is_active': 1,
      'created_at': at,
      'updated_at': at,
    });
    await db.insert('store_inventory', {
      'id': 'si',
      'store_id': 'main',
      'product_id': 'rice',
      'on_hand_milliunits': 100000,
      'cloud_on_hand_milliunits': 100000,
      'reorder_milliunits': 5000,
      'created_at': at,
      'updated_at': at,
    });
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe',
      'created_at': at,
    });
  }

  Future<SyncRuntime> runtimeFor(
    WidgetTester tester,
    SyncBackend backend,
  ) async {
    final service = SyncService(
      SqfliteSyncOutboxRepository(db),
      backend,
      puller: CloudSyncPuller(backend: backend, db: db),
    );
    // Populate the status the way the background loop would. Runs inside
    // runAsync because sqflite uses real timers, which the widget tester's
    // fake clock never advances.
    await tester.runAsync(() => service.syncNow());
    return SyncRuntime(
      service: service,
      puller: CloudSyncPuller(backend: backend, db: db),
    );
  }

  Future<void> pumpSettings(
    WidgetTester tester,
    SyncRuntime runtime, {
    User? as,
  }) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: SettingsScreen(
          currentUser: as ?? owner,
          backend: NativeBackend(
            db: db,
            deviceId: 'test-device',
            users: repository,
            syncRuntime: runtime,
          ),
          onLogout: () {},
          isDarkMode: true,
          onToggleTheme: () {},
        ),
      ),
    );
    // The bank list is read from the real database when the page opens.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
  }

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    repository = SqfliteUserRepository(db);
    sales = SqfliteSaleRepository(db);
    await seed(db);
  });

  testWidgets('the owner throws away a refused sale after being told what it takes back', (
    tester,
  ) async {
    final outbox = SqfliteSyncOutboxRepository(db);
    await tester.runAsync(() async {
      await sell('s1');
      final entry = (await outbox.pending()).firstWhere(
        (e) => e.entityType == SyncEntities.sale,
      );
      await outbox.markQuarantined({entry.id: 'refused'});
    });
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await pumpSettings(tester, await runtimeFor(tester, _HealthyBackend()));
    await settle();
    await tester.ensureVisible(find.text('Rejected sync records'));
    await tester.tap(find.text('Rejected sync records'));
    await settle();
    await tester.tap(find.byTooltip('Discard record'));
    await settle();
    expect(find.text('Discard rejected record?'), findsOneWidget);
    await tester.tap(find.text('Discard'));
    await settle();
    expect(find.text('No rejected records are being held.'), findsOneWidget);
    expect(await tester.runAsync(() => db.query('sales')), isEmpty);
  });

  testWidgets('no Discard record button without the right to throw away', (
    tester,
  ) async {
    final outbox = SqfliteSyncOutboxRepository(db);
    await tester.runAsync(() async {
      await sell('s1');
      final entry = (await outbox.pending()).firstWhere(
        (e) => e.entityType == SyncEntities.sale,
      );
      await outbox.markQuarantined({entry.id: 'refused'});
    });
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await pumpSettings(
      tester,
      await runtimeFor(tester, _HealthyBackend()),
      as: User(
        id: 'till',
        username: 'till',
        passwordHash: '',
        salt: '',
        role: 'CASHIER',
        permissions: const ['pos', 'rights:2'],
      ),
    );
    await settle();
    await tester.ensureVisible(find.text('Rejected sync records'));
    await tester.tap(find.text('Rejected sync records'));
    await settle();
    expect(find.byTooltip('Retry upload'), findsOneWidget);
    expect(find.byTooltip('Discard record'), findsNothing);
  });

}
