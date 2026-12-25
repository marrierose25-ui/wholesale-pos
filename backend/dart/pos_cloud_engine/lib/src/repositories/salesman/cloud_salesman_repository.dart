import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/salesman.dart';
import 'package:uuid/uuid.dart';

import '../../api/cloud_api_client.dart';

/// Web/PWA [SalesmanRepository] over the `pos-api` Edge Function. The server
/// takes the user from the session, so [userId] is not sent. New ids are made
/// here, so a request repeated after a lost answer changes nothing twice.
class CloudSalesmanRepository implements SalesmanRepository {
  final CloudApiClient _api;

  CloudSalesmanRepository(this._api);

  static String _newId() => const Uuid().v4();

  @override
  Future<SalesmanBook> book({required String userId}) async =>
      SalesmanBook.fromRows(await _api.call('salesman_book'));

  @override
  Future<List<SalesmanSale>> toGive({required String userId}) async {
    final json = await _api.call('salesman_to_give');
    return [
      for (final row in (json['sales'] as List? ?? const []))
        SalesmanSale.fromMap(Map<String, Object?>.from(row as Map)),
    ];
  }

  @override
  Future<String> saveItem({
    String? id,
    required String name,
    required String unit,
    required int? boughtPriceMinorUnits,
    required int sellingPriceMinorUnits,
    required int quantityMilliunits,
    required String userId,
  }) async {
    final itemId = id ?? _newId();
    await _api.call('save_salesman_item', {
      'id': itemId,
      'name': name,
      'unit': unit,
      'bought_price_minor_units': ?boughtPriceMinorUnits,
      'price_minor_units': sellingPriceMinorUnits,
      'quantity_milliunits': quantityMilliunits,
    });
    return itemId;
  }

  @override
  Future<void> adjustItem({
    required String itemId,
    required int deltaMilliunits,
    required String reason,
    required String userId,
  }) => _api.call('adjust_salesman_item', {
    'id': _newId(),
    'item_id': itemId,
    'quantity_milliunits': deltaMilliunits,
    'reason': reason,
  });

  @override
  Future<String> saveSale({
    String? saleId,
    required String itemId,
    required String customerName,
    required int quantityMilliunits,
    required int unitPriceMinorUnits,
    required String userId,
  }) async {
    final id = saleId ?? _newId();
    await _api.call(
      saleId == null ? 'create_salesman_sale' : 'edit_salesman_sale',
      {
        'id': id,
        'item_id': itemId,
        'customer_name': customerName,
        'quantity_milliunits': quantityMilliunits,
        'price_minor_units': unitPriceMinorUnits,
      },
    );
    return id;
  }

  @override
  Future<void> release(String saleId, {required String userId}) =>
      _api.call('release_salesman_sale', {'id': saleId});

  @override
  Future<void> give(String saleId, {required String userId}) =>
      _api.call('give_salesman_sale', {'id': saleId});

  @override
  Future<void> cancel(String saleId, {required String userId}) =>
      _api.call('cancel_salesman_sale', {'id': saleId});

  @override
  Future<void> archive(String saleId, {required String userId}) =>
      _api.call('archive_salesman_sale', {'id': saleId});

  @override
  Future<void> pay(
    String saleId, {
    required int cashMinor,
    required int bankMinor,
    required String userId,
  }) => _api.call('pay_salesman_sale', {
    'id': saleId,
    'payment_id': _newId(),
    'cash_minor_units': cashMinor,
    'bank_minor_units': bankMinor,
  });
}
