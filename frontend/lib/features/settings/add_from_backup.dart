import 'dart:convert';

import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/backend/app_backend.dart';
import '../../core/utils/unzip.dart';
import 'local_data_ops_provider.dart' show LocalDataOpsProvider;

/// Adds the items, their stores and stock, the customers and the faktur cities
/// of a backup file to this shop. Unlike a restore it replaces nothing, and
/// every row goes to the other devices, because the normal saves queue it.
///
/// What the shop has already is left as it is, so the same file can be used
/// again after it stopped half way.
Future<({int items, int customers})> addFromBackup(
  AppBackend backend,
  List<int> bytes, {
  required int schemaVersion,
  required String userId,
  void Function(String what, int done, int all)? onProgress,
}) {
  Future<({int items, int customers})> add() => _add(
    backend,
    bytes,
    schemaVersion: schemaVersion,
    userId: userId,
    onProgress: onProgress,
  );
  // A till writes one audit row for the whole file.
  return backend is LocalDataOpsProvider
      ? (backend as LocalDataOpsProvider).localDataOps.importFromFile(
          userId,
          add,
        )
      : add();
}

Future<({int items, int customers})> _add(
  AppBackend backend,
  List<int> bytes, {
  required int schemaVersion,
  required String userId,
  void Function(String what, int done, int all)? onProgress,
}) async {
  final List<Map<String, dynamic>> Function(String) table;
  var isCloud = false;
  try {
    List<int> raw = bytes;
    if (bytes.length > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) {
      raw = await gunzip(bytes);
    }
    final data = jsonDecode(utf8.decode(raw)) as Map;
    isCloud = data['kind'] == 'cloud';
    if (isCloud) {
      if (data['format'] != 1) throw const FormatException();
    } else {
      // An older file has every table this reads.
      final version = data['version'] as int;
      if (version < 1 || version > schemaVersion) throw const FormatException();
    }
    final tables = isCloud ? data['tables'] as Map : data;
    table = (name) => [
      for (final row in tables[name] as List)
        if ((row as Map)['deleted_at'] == null) row.cast<String, dynamic>(),
    ];
    for (final name in const [
      'stores',
      'products',
      'store_inventory',
      'pos_customers',
      'faktur_cities',
      'bulk_customers',
    ]) {
      table(name);
    }
  } catch (_) {
    throw Exception('This is not a backup file of this version of the app.');
  }
  final inventory = backend.inventory!;
  final credit = backend.credit!;
  final bulk = backend.bulkOrders!;
  String key(Object? name) => '$name'.trim().toLowerCase();

  final storeRows = table('stores');
  final stocks = <String, List<Map<String, dynamic>>>{};
  for (final row in table('store_inventory')) {
    stocks.putIfAbsent(row['product_id'] as String, () => []).add(row);
  }
  final stores = <String, String>{};
  Future<String> storeFor(String fileId) async {
    final known = stores[fileId];
    if (known != null) return known;
    final row = storeRows.firstWhere((r) => r['id'] == fileId);
    final name = row['name'] as String;
    Future<String?> find() async => (await inventory.getStores())
        .where((s) => key(s.name) == key(name))
        .firstOrNull
        ?.id;
    var id = await find();
    if (id == null) {
      await inventory.createStore(name);
      id = (await find())!;
      final flags = inventory as StorePosConfigurationRepository;
      final on = isCloud ? true : 1;
      if (row['pos_direct_deduction'] == on) {
        await flags.setStorePosDirectDeductionAsOwner(id, true, userId: userId);
      }
      if (row['auto_picklist'] == on) {
        await flags.setStoreAutoPicklistAsOwner(id, true, userId: userId);
      }
    }
    return stores[fileId] = id;
  }

  final products = [
    ...await backend.products.getAllActive(),
    ...await backend.products.getAllInactive(),
  ];
  final productIds = {for (final p in products) p.id};
  final productNames = {for (final p in products) key(p.name)};
  final codes = {for (final p in products) key(p.code)};
  var items = 0;
  final productRows = table('products');
  var doneItems = 0;
  for (final row in productRows) {
    final product = Product.fromMap({...row, 'image_id': null});
    if (product.isActive &&
        !productIds.contains(product.id) &&
        productNames.add(key(product.name))) {
      var code = product.code;
      for (var n = 1; !codes.add(key(code)); n++) {
        code = 'SKU-${'$n'.padLeft(5, '0')}';
      }
      await inventory.createProductWithStockMulti(
        product: Product.fromMap({...row, 'image_id': null, 'code': code}),
        storeStocks: [
          for (final s in stocks[product.id] ?? const <Map<String, dynamic>>[])
            MultiStoreStock(
              storeId: await storeFor(s['store_id'] as String),
              onHandMilliunits: s['on_hand_milliunits'] as int,
              reorderMilliunits: s['reorder_milliunits'] as int,
            ),
        ],
      );
      items++;
    }
    doneItems++;
    onProgress?.call('Items', doneItems, productRows.length);
  }

  // Two people can have one name, so the phone counts too.
  String person(Object? name, Object? phone) => '${key(name)}|${phone ?? ''}';
  final people = {
    for (final c in await credit.listCustomers()) person(c.name, c.phone): c.id,
  };
  final customers = <String, String>{};
  var added = 0;
  final customerRows = table('pos_customers');
  var doneCustomers = 0;
  for (final row in customerRows) {
    final id = row['id'] as String;
    if (id != 'walk-in' && id != 'giveaway') {
      final who = person(row['name'], row['phone']);
      if (people[who] == null) {
        await credit.saveCustomer(
          PosCustomer(
            id: id,
            name: row['name'] as String,
            phone: row['phone'] as String?,
            notes: row['notes'] as String?,
            createdAt: DateTime.now(),
          ),
        );
        people[who] = id;
        added++;
      }
      customers[id] = people[who]!;
    }
    doneCustomers++;
    onProgress?.call('Customers', doneCustomers, customerRows.length);
  }

  final cities = {for (final c in await bulk.listCities()) key(c.name): c.id};
  final cityNames = {
    for (final row in table('faktur_cities')) row['id']: row['name'] as String,
  };
  final onFaktur = {
    for (final b in await bulk.listBulkCustomers()) b.customer.id,
  };
  for (final row in table('bulk_customers')) {
    final customerIdKey = isCloud ? 'pos_customer_id' : 'customer_id';
    final customer = customers[row[customerIdKey]];
    final city = cityNames[row['city_id']];
    if (customer == null || city == null || !onFaktur.add(customer)) continue;
    cities[key(city)] ??= (await bulk.saveCity(name: city, userId: userId)).id;
    await bulk.addBulkCustomer(
      customer,
      cityId: cities[key(city)]!,
      userId: userId,
    );
  }
  return (items: items, customers: added);
}
