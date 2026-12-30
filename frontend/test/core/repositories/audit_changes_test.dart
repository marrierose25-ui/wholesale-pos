import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

void main() {
  late Database db;
  late SqfliteProductRepository products;
  late SqfliteCreditRepository credit;
  final at = DateTime(2026, 12, 30, 8);

  Product sugar({int price = 120000, int bought = 100000}) => Product(
    id: 'p1',
    name: 'Sugar',
    code: 'S',
    unit: 'Kg',
    sellingPriceMinorUnits: price,
    boughtPriceMinorUnits: bought,
    createdAt: at,
    updatedAt: at,
  );

  Future<List<String>> log() async => [
    for (final r in await db.query('audit_logs', orderBy: 'action, details'))
      '${r['user_id']} ${r['action']} ${r['details']}',
  ];

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    for (final (id, role, permissions) in [
      ('owner', 'OWNER', '[]'),
      ('clerk', 'CASHIER', '["audit"]'),
    ]) {
      await db.insert('users', {
        'id': id,
        'username': id,
        'password_hash': 'x',
        'salt': 'y',
        'role': role,
        'permissions': permissions,
        'created_at': at.toIso8601String(),
      });
    }
    SyncOutbox.signedInUserId = 'owner';
    products = SqfliteProductRepository(db);
    credit = SqfliteCreditRepository(db);
  });

  tearDown(() async {
    SyncOutbox.signedInUserId = null;
    await db.close();
  });

  test('a price change is one row with both numbers and the person', () async {
    await products.save(sugar());
    await db.delete('audit_logs');
    await products.update(sugar(price: 125000), actorUserId: 'owner');
    await products.update(sugar(price: 125000), actorUserId: 'owner');
    expect(await log(), [
      'owner PRODUCT_UPDATED Sugar: selling price 1,200.00 to 1,250.00 Br',
    ]);
  });

  test('adding, removing and bringing back an item', () async {
    await products.save(sugar());
    await products.deactivate('p1');
    await products.reactivate('p1');
    expect(await log(), [
      'owner PRODUCT_COST_CHANGED Sugar: bought price 0.00 to 1,000.00 Br',
      'owner PRODUCT_CREATED Sugar: added, selling price 1,200.00 Br',
      'owner PRODUCT_DELETED Sugar: removed',
      'owner PRODUCT_RESTORED Sugar: brought back',
    ]);
  });

  test('a bought price change is hidden without cost rights', () async {
    await products.save(sugar());
    final reports = SqfliteReportingRepository(db);
    Future<List<Object?>> actions(String user) async => [
      for (final r in await reports.getAuditLogs(userId: user)) r['action'],
    ];
    expect(await actions('owner'), contains('PRODUCT_COST_CHANGED'));
    expect(await actions('clerk'), ['PRODUCT_CREATED']);
  });

  test('customers added, changed and removed', () async {
    final abebe = PosCustomer(id: 'c1', name: 'Abebe', createdAt: at);
    await credit.saveCustomer(abebe);
    await credit.saveCustomer(abebe);
    await credit.saveCustomer(
      PosCustomer(id: 'c1', name: 'Abebe', phone: '0911', createdAt: at),
    );
    await credit.deleteCustomer('c1', actorUserId: 'owner');
    expect(await log(), [
      'owner CUSTOMER_CREATED Abebe: added',
      'owner CUSTOMER_DELETED Abebe: removed',
      'owner CUSTOMER_UPDATED Abebe: phone none to 0911',
    ]);
  });
}
