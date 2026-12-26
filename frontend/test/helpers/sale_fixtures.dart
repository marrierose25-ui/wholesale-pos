import 'package:sqflite/sqflite.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

/// Shared fixtures for tests that record sales through
/// `SqfliteSaleRepository.saveSale`. Since inventory-only selling became
/// mandatory, every saved sale line needs a real catalogue product, a
/// POS-enabled store and a stocked `store_inventory` row — these helpers
/// insert exactly that minimum graph.

/// Inserts one POS-enabled store, one active product and its stock row.
/// Idempotent per call site: use distinct ids when seeding several products.
Future<void> seedSellableStock(
  Database db, {
  required String storeId,
  required String productId,
  String storeName = 'Test Store',
  String productName = 'Test Product',
  String unit = 'piece',
  int onHandMilliunits = 100000,
  int sellingPriceMinorUnits = 10000,
}) async {
  final now = DateTime.now().toIso8601String();
  await db.insert('stores', {
    'id': storeId,
    'name': storeName,
    'pos_direct_deduction': 1,
    'created_at': now,
    'updated_at': now,
  });
  await db.insert('products', {
    'id': productId,
    'name': productName,
    'code': productId.toUpperCase(),
    'unit': unit,
    'selling_price_minor_units': sellingPriceMinorUnits,
    'bought_price_minor_units': 0,
    'is_active': 1,
    'created_at': now,
    'updated_at': now,
  });
  await db.insert('store_inventory', {
    'id': 'stock-$storeId-$productId',
    'store_id': storeId,
    'product_id': productId,
    'on_hand_milliunits': onHandMilliunits,
    'reorder_milliunits': 0,
    'created_at': now,
    'updated_at': now,
  });
}

/// A valid inventory-linked [SaleItem]: real product id, selected store and
/// a positive billing quantity whose total matches price x quantity.
SaleItem sellableSaleItem({
  required String id,
  required String saleId,
  String productId = 'prod-1',
  String stockStoreId = 'store-1',
  String productName = 'Test Product',
  int unitPriceMinorUnits = 10000,
  int billingQuantityMilliunits = 1000,
  int? lineTotalMinorUnits,
  String? quantityText,
  String? notes,
}) {
  final total =
      lineTotalMinorUnits ??
      MoneyUtils.tryLineTotalMinorUnits(
            unitPriceMinorUnits,
            billingQuantityMilliunits,
          ) ??
      0;
  return SaleItem(
    id: id,
    saleId: saleId,
    productId: productId,
    stockStoreId: stockStoreId,
    productNameSnapshot: productName,
    unitPriceSnapshotMinorUnits: unitPriceMinorUnits,
    quantityText:
        quantityText ?? '1',
    billingQuantityMilliunits: billingQuantityMilliunits,
    lineDiscountMinorUnits: 0,
    lineTotalMinorUnits: total,
    notes: notes,
  );
}

/// In-memory [PosInventoryRepository] for widget tests: canned sellable
/// stores and per-store search results, with every call recorded.
class FakePosInventoryRepository implements PosInventoryRepository {
  List<PosSellableStore> stores = [];
  final Map<String, List<PosInventoryProductMatch>> results = {};
  final List<({String storeId, String query})> searches = [];
  Object? storeError;
  Object? searchError;

  @override
  Future<List<PosSellableStore>> getSellableStores() async {
    if (storeError != null) throw storeError!;
    return stores;
  }

  @override
  Future<List<PosInventoryProductMatch>> searchProducts({
    required String storeId,
    required String query,
    int limit = 20,
  }) async {
    searches.add((storeId: storeId, query: query));
    if (searchError != null) throw searchError!;
    return results[storeId] ?? const [];
  }
}

/// In-memory [CreditRepository] for widget tests: a mutable customer
/// directory with an append-only repayment ledger. Balances derive from
/// seeded [debts] minus repayments, mirroring the real repository's
/// contract closely enough for picker and form tests.
class FakeCreditRepository implements CreditRepository {
  final List<PosCustomer> customers = [];
  final List<CreditRepayment> repayments = [];

  /// Loan tenders per customer id, seeded by tests that need a non-zero
  /// outstanding balance.
  final Map<String, int> debts = {};

  @override
  Future<List<PosCustomer>> listCustomers() async {
    final active = customers.where((c) => !c.isDeleted).toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return active;
  }

  @override
  Future<void> saveCustomer(PosCustomer customer) async {
    final index = customers.indexWhere((c) => c.id == customer.id);
    if (index >= 0) {
      customers[index] = customer;
    } else {
      customers.add(customer);
    }
  }

  @override
  Future<void> deleteCustomer(
    String customerId, {
    required String actorUserId,
  }) async {
    final index = customers.indexWhere((c) => c.id == customerId);
    if (index < 0) return;
    final c = customers[index];
    customers[index] = PosCustomer(
      id: c.id,
      name: c.name,
      phone: c.phone,
      notes: c.notes,
      createdAt: c.createdAt,
      updatedAt: DateTime.now(),
      deletedAt: DateTime.now(),
    );
  }

}

/// Seed a repayment written by an older version for legacy-data tests.
Future<void> insertLegacyRepayment(Database db, {
  required String id, required String customerId, required int cashMinorUnits,
  required int bankMinorUnits, String? note, String? shiftId,
  required String createdBy, required DateTime createdAt,
}) async {
  await db.insert('credit_repayments', {
    'id': id, 'customer_id': customerId, 'cash_minor_units': cashMinorUnits,
    'bank_minor_units': bankMinorUnits, 'note': note, 'shift_id': shiftId,
    'created_by': createdBy, 'created_at': createdAt.toIso8601String(),
  });
}
