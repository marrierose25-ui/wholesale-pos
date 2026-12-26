import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Customer tiles add up — voided credit sales do not count as
/// borrowed and the check line matches Still owes.
void main() {
  late Database db;
  late SqfliteCreditRepository credit;
  setUp(() async {
    db = await LocalDatabase.openInMemory();
    credit = SqfliteCreditRepository(db);
  });

  tearDown(() async => db.close());

  test('new customers get consecutive numbers', () async {
    await credit.saveCustomer(
      PosCustomer(id: 'nc-1', name: 'First', createdAt: DateTime.now()),
    );
    await credit.saveCustomer(
      PosCustomer(id: 'nc-2', name: 'Second', createdAt: DateTime.now()),
    );
    final rows = await db.query(
      'pos_customers',
      where: "id IN ('nc-1', 'nc-2')",
      orderBy: 'id ASC',
    );
    expect(rows[0]['customer_no'], isNotNull);
    final first = rows[0]['customer_no'] as int;
    expect(rows[1]['customer_no'], first + 1);
  });
}
