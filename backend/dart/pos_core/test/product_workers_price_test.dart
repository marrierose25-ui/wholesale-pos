import 'package:pos_core/pos_core.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 12, 17, 8);

  Product product({
    required int workersPrice,
    List<ProductPackUnit> packUnits = const [],
  }) => Product(
    id: 'p1',
    name: 'Sugar',
    code: 'SUG',
    unit: 'Carton',
    packUnits: packUnits,
    sellingPriceMinorUnits: 10000,
    workersPriceMinorUnits: workersPrice,
    createdAt: t0,
    updatedAt: t0,
  );

  test('workers price scales by the unit chain with round-half-up', () {
    final chain = product(
      workersPrice: 1000,
      packUnits: const [
        ProductPackUnit(unit: 'Pack', factorMilliunits: 2000),
        ProductPackUnit(unit: 'Piece', factorMilliunits: 6000),
      ],
    );

    expect(chain.workersPriceForUnitIndex(0), 1000);
    expect(chain.workersPriceForUnitIndex(1), 500);
    expect(chain.workersPriceForUnitIndex(2), 83);
  });

  test('half a minor unit rounds up, never down', () {
    final chain = product(
      workersPrice: 1,
      packUnits: const [ProductPackUnit(unit: 'Pack', factorMilliunits: 2000)],
    );

    expect(chain.workersPriceForUnitIndex(1), 1);
  });

  test('workers price survives map serialization', () {
    final source = product(workersPrice: 4550);
    final restored = Product.fromMap(source.toMap());

    expect(restored.workersPriceMinorUnits, 4550);
    expect(source.toMap()['workers_price_minor_units'], 4550);
  });
}
