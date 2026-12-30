import 'package:pos_core/sales.dart';
import 'package:pos_core/salesman.dart';

/// Salesman. Rights and rules are checked by the implementation:
/// the 'salesman' tick reads the book, adds and releases a sale and asks for a
/// payment, a warehouse user gives, everything else is the owner's.
abstract interface class SalesmanRepository {
  /// [SalesmanBook.costs] is filled for an owner only.
  Future<SalesmanBook> book({required String userId});

  /// Released sales that still wait in the warehouse.
  Future<List<SalesmanSale>> toGive({required String userId});

  /// With no [id] a new load; with one, an edit of it. Returns the item id.
  /// A null [boughtPriceMinorUnits] in an edit leaves the bought price alone.
  Future<String> saveItem({
    String? id,
    required String name,
    required String unit,
    required int? boughtPriceMinorUnits,
    required int sellingPriceMinorUnits,
    required int quantityMilliunits,
    required String userId,
  });

  Future<void> adjustItem({
    required String itemId,
    required int deltaMilliunits,
    required String reason,
    required String userId,
  });

  /// Creates a sale, or edits [saleId]. The customer is found by name (any
  /// letter case) and added when new. Returns the sale id.
  Future<String> saveSale({
    String? saleId,
    required String itemId,
    required String customerName,
    required int quantityMilliunits,
    required int unitPriceMinorUnits,
    required String userId,
  });

  Future<void> release(String saleId, {required String userId});
  Future<void> give(String saleId, {required String userId});

  /// Owner only. The goods wait in the Warehouse again; the money stays.
  Future<void> undoGive(String saleId, {required String userId});

  /// Owner only. [refund] says how the paid money goes back; without it an
  /// older app's cancel, which gives each payment back the way it came.
  Future<void> cancel(
    String saleId, {
    RefundWay? refund,
    required String userId,
  });

  /// Owner only. A payment that counts is marked undone; its cash leaves the
  /// Register on the day of the undo.
  Future<void> undoPayment(
    SalesmanPayment payment, {
    required String userId,
  });

  /// Owner only. Goods that were given come back; [refund] says how the money
  /// that is now too much goes back, asked for when there is any.
  Future<void> returnGoods(
    String saleId, {
    required int quantityMilliunits,
    required String reason,
    RefundWay? refund,
    required String userId,
  });

  /// An owner's payment counts at once. Anyone else's waits for the owner.
  /// Cash goes into the drawer when it counts.
  Future<void> pay(
    String saleId, {
    required int cashMinor,
    required int bankMinor,
    String? bankName,
    required String userId,
  });
  Future<void> approvePayment(
    SalesmanPayment payment, {
    required String userId,
  });
  Future<void> rejectPayment(
    SalesmanPayment payment, {
    required String userId,
  });
}
