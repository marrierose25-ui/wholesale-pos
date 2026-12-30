import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/sales.dart';
import 'package:pos_core/salesman.dart';
import 'package:uuid/uuid.dart';

import '../../api/cloud_api_client.dart';

/// Web/PWA [SalesmanRepository] over the `pos-api` Edge Function. The server
/// takes the user from the session, so [userId] is not sent. New ids are made
/// here, so a request repeated after a lost answer changes nothing twice.
class CloudSalesmanRepository implements SalesmanRepository {
  final CloudApiClient _api;

  CloudSalesmanRepository(this._api);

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
    final json = await _api.call('save_salesman_item', {
      'id': ?id,
      'name': name,
      'unit': unit,
      'bought_price_minor_units': ?boughtPriceMinorUnits,
      'price_minor_units': sellingPriceMinorUnits,
      'quantity_milliunits': quantityMilliunits,
    }, id == null ? 'id' : null);
    return id ?? json['id'] as String;
  }

  @override
  Future<void> adjustItem({
    required String itemId,
    required int deltaMilliunits,
    required String reason,
    required String userId,
  }) => _api.call('adjust_salesman_item', {
    'item_id': itemId,
    'quantity_milliunits': deltaMilliunits,
    'reason': reason,
  }, 'id');

  @override
  Future<String> saveSale({
    String? saleId,
    required String itemId,
    required String customerName,
    required int quantityMilliunits,
    required int unitPriceMinorUnits,
    required String userId,
  }) async {
    final json = await _api.call(
      saleId == null ? 'create_salesman_sale' : 'edit_salesman_sale',
      {
        'id': ?saleId,
        'item_id': itemId,
        'customer_name': customerName,
        'quantity_milliunits': quantityMilliunits,
        'price_minor_units': unitPriceMinorUnits,
      },
      saleId == null ? 'id' : null,
    );
    return saleId ?? json['id'] as String;
  }

  @override
  Future<void> release(String saleId, {required String userId}) =>
      _api.call('release_salesman_sale', {'id': saleId});

  @override
  Future<void> give(String saleId, {required String userId}) =>
      _api.call('give_salesman_sale', {'id': saleId});

  @override
  Future<void> undoGive(String saleId, {required String userId}) =>
      _api.call('undo_give_salesman_sale', {'id': saleId});

  @override
  Future<void> cancel(
    String saleId, {
    RefundWay? refund,
    required String userId,
  }) => _api.call('cancel_salesman_sale', {
    'id': saleId,
    'refund': ?refund?.toJson(),
  });

  @override
  Future<void> undoPayment(
    SalesmanPayment payment, {
    required String userId,
  }) => _api.call('undo_salesman_payment', {
    'id': payment.saleId,
    'payment_id': payment.id,
  });

  @override
  Future<void> returnGoods(
    String saleId, {
    required int quantityMilliunits,
    required String reason,
    RefundWay? refund,
    required String userId,
  }) => _api.call('return_salesman_sale', {
    'id': saleId,
    'return_id': const Uuid().v4(),
    'quantity_milliunits': quantityMilliunits,
    'reason': reason,
    'refund': ?refund?.toJson(),
  });

  @override
  Future<void> pay(
    String saleId, {
    required int cashMinor,
    required int bankMinor,
    String? bankName,
    required String userId,
  }) => _api.call('pay_salesman_sale', {
    'id': saleId,
    'cash_minor_units': cashMinor,
    'bank_minor_units': bankMinor,
    'bank_name': ?bankName,
  }, 'payment_id');

  @override
  Future<void> approvePayment(
    SalesmanPayment payment, {
    required String userId,
  }) => _api.call('approve_salesman_payment', {
    'id': payment.saleId,
    'payment_id': payment.id,
  });

  @override
  Future<void> rejectPayment(
    SalesmanPayment payment, {
    required String userId,
  }) => _api.call('reject_salesman_payment', {
    'id': payment.saleId,
    'payment_id': payment.id,
  });
}
