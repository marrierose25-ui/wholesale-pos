import '../utils/money_utils.dart';
import 'package:pos_core/sales.dart';

/// One sale line still waiting for a collect-later customer.
class WaitingPickupLine {
  final String saleItemId;
  final String? productId;
  final String productName;
  final int orderedMilliunits;
  final int collectedMilliunits;
  final int cancelledMilliunits;
  final int waitingMilliunits;
  final int atWarehouseMilliunits;
  final int? unitFactorMilliunits;

  /// The item's smallest unit, the one every quantity here is counted in.
  final String stockUnit;

  /// "187.5 kg".
  String qtyText(int milliunits) =>
      '${MoneyUtils.milliunitsToString(milliunits)} $stockUnit'.trim();

  /// Quantity still free to hand over or send (`waiting - at warehouse`).
  int get freeMilliunits {
    final free = waitingMilliunits - atWarehouseMilliunits;
    return free > 0 ? free : 0;
  }

  /// The line's revenue after its header-discount share — the base the
  /// The cancelled-quantity share is computed from, so a confirm
  /// dialog can show the exact refund [PickupRepository.cancelRemainder]
  /// will return.
  final int revenueMinorUnits;

  const WaitingPickupLine({
    required this.saleItemId,
    this.productId,
    required this.productName,
    required this.orderedMilliunits,
    required this.collectedMilliunits,
    required this.cancelledMilliunits,
    required this.waitingMilliunits,
    this.atWarehouseMilliunits = 0,
    this.unitFactorMilliunits,
    this.stockUnit = '',
    this.revenueMinorUnits = 0,
  });
}

/// A collect-later sale with the lines still waiting on it. [listDone] rows
/// carry the same shape with every line fully resolved (nothing waiting).
class WaitingPickupOrder {
  final String saleId;
  final String receiptNumber;
  final String customerName;

  /// The credit-customer id the sale is booked against — the same value a
  /// swap replacement must carry. May be null on pre-directory sales.
  final String? customerId;

  /// Contact number for the To-give/Pickups cards. Joined from
  /// the customer directory; null when the customer is unknown or offline.
  final String? customerPhone;

  /// The stock store the sale's lines were deducted from —
  /// the first non-null stock store across the sale's items. Null on sales
  /// posted before stock stores were tracked.
  final String? saleStoreId;

  /// True when [saleStoreId] is a warehouse store (auto_picklist = 1). The
  /// detail screen then offers "Send to warehouse" as the primary action and
  /// moves "Hand over now" into the 3-dot menu.
  final bool saleFromWarehouseStore;
  final DateTime saleDate;
  final List<WaitingPickupLine> lines;
  final int waitingItemCount;

  /// The sale's LOAN tender total and how much of it is still
  /// available to take a refund "Off the loan" (loan minus earlier LOAN
  /// cancellations).
  final int loanMinorUnits;
  final int loanAvailableMinorUnits;

  const WaitingPickupOrder({
    required this.saleId,
    required this.receiptNumber,
    required this.customerName,
    this.customerId,
    this.customerPhone,
    this.saleStoreId,
    this.saleFromWarehouseStore = false,
    required this.saleDate,
    required this.lines,
    required this.waitingItemCount,
    this.loanMinorUnits = 0,
    this.loanAvailableMinorUnits = 0,
  });
}

/// A warehouse (auto-picklist) store the owner can send collect-later goods
/// to from the Pickups screen.
class PickupWarehouseStore {
  final String id;
  final String name;

  const PickupWarehouseStore({required this.id, required this.name});
}

/// Append-only pickup/cancel history for one sale.
class PickupHistoryRow {
  final String id;
  final String saleItemId;
  final String kind;
  final int quantityMilliunits;
  final int refundMinorUnits;
  final String? refundMethod;
  final String? bankName;
  final String createdBy;

  /// Display name of [createdBy] when the directory knows it.
  final String? actorName;
  final DateTime createdAt;
  final String? note;

  const PickupHistoryRow({
    required this.id,
    required this.saleItemId,
    required this.kind,
    required this.quantityMilliunits,
    required this.refundMinorUnits,
    this.refundMethod,
    this.bankName,
    required this.createdBy,
    this.actorName,
    required this.createdAt,
    this.note,
  });
}

/// One item of a collect-later refund: how much came back and its value.
class PickupRefundLine {
  final String saleItemId;
  final String productName;

  /// The item's smallest unit, the one [quantityMilliunits] counts in.
  final String stockUnit;
  final int quantityMilliunits;
  final int amountMinorUnits;

  const PickupRefundLine({
    required this.saleItemId,
    required this.productName,
    this.stockUnit = '',
    required this.quantityMilliunits,
    required this.amountMinorUnits,
  });

  String get qtyText =>
      '${MoneyUtils.milliunitsToString(quantityMilliunits)} $stockUnit'.trim();
}

/// One part of the money given back: cash, bank (with its name) or loan.
class PickupRefundPart {
  final String method;
  final String? bankName;
  final int amountMinorUnits;

  const PickupRefundPart({
    required this.method,
    this.bankName,
    required this.amountMinorUnits,
  });
}

/// One refund of collect-later goods, on the day it was made. A refund paid
/// both ways is one refund with two parts; its rows in `sale_pickups` are
/// grouped by the moment and the person who made it.
class PickupRefund {
  /// The first row's id: stable across devices.
  final String id;
  final String saleId;
  final String receiptNumber;
  final String customerName;
  final String? customerId;
  final DateTime saleDate;
  final DateTime createdAt;
  final String createdBy;
  final String? actorName;
  final String? note;
  final int refundMinorUnits;
  final List<PickupRefundPart> parts;
  final List<PickupRefundLine> lines;

  const PickupRefund({
    required this.id,
    required this.saleId,
    required this.receiptNumber,
    required this.customerName,
    this.customerId,
    required this.saleDate,
    required this.createdAt,
    required this.createdBy,
    this.actorName,
    this.note,
    required this.refundMinorUnits,
    this.parts = const [],
    this.lines = const [],
    this.isFaktur = false,
  });

  /// True for a refund of a faktur's ቀሪ እቃ lines.
  final bool isFaktur;

  /// A swap writes CANCEL rows too, marked with `SWAP:<new receipt>`.
  bool get isSwap => note != null && note!.startsWith('SWAP:');
}

/// Result of an atomic collect-later swap.
class SwapResult {
  final int refundMinor;
  final String newSaleId;
  final String newReceiptNumber;

  const SwapResult({
    required this.refundMinor,
    required this.newSaleId,
    required this.newReceiptNumber,
  });
}

/// collect-later ledger. Every write is append-only: a correction is a new
/// row, never an update or delete of an existing one.
abstract class PickupRepository {
  /// Open collect-later sales with their lines' waiting quantities.
  Future<List<WaitingPickupOrder>> listWaiting({String? search});

  /// Collect-later sales with nothing left waiting whose sale date falls in
  /// the last 30 days, or on/after [from] when given. Every line reports its final
  /// Bought / Collected / Cancelled split; the details are read-only.
  Future<List<WaitingPickupOrder>> listDone({String? search, DateTime? from});

  /// Records PICKUP rows. No stock movement — stock left at sale time.
  /// Quantities are in each line's SMALLEST unit (milliunits) — the same
  /// unit [WaitingPickupLine] reports and `sale_pickups` stores.
  Future<void> recordPickup({
    required String saleId,
    required Map<String, int> quantitiesMilliunits,
    required String userId,
  });

  /// Undoes a hand pickup (OWNER_ONLY). No stock movement — stock left at sale time.
  Future<void> undoPickup({
    required String saleId,
    required String saleItemId,
    required int quantityMilliunits,
    required String userId,
  });

  /// Records CANCEL rows, returns stock at the line's sale cost and refunds
  /// the customer. Quantities are in each line's SMALLEST unit (milliunits).
  /// [refundMethod] is CASH, BANK, BOTH or LOAN; [refundCashMinor] is the cash
  /// part of BOTH, the rest goes by bank.
  Future<int> cancelRemainder({
    required String saleId,
    required Map<String, int> cancelMilliunits,
    required String refundMethod,
    int refundCashMinor = 0,
    String? bankName,
    required String userId,
  });

  /// Owner-only atomic swap: cancel part of the old sale and save a new
  /// collect-later sale in one transaction.
  /// [cancelMilliunits] is in each line's SMALLEST unit (milliunits).
  Future<SwapResult> swap({
    required String saleId,
    required Map<String, int> cancelMilliunits,
    required Sale newSale,
    required String userId,
  });

  /// Append-only history shown on the pickup detail screen.
  Future<List<PickupHistoryRow>> listHistory({required String saleId});

  /// Every refund of collect-later goods made on or after [from] and before
  /// [to], newest first, each with its items, money and how it was given.
  Future<List<PickupRefund>> listRefunds({
    required DateTime from,
    required DateTime to,
  });

  /// Every refund of a faktur's ቀሪ እቃ goods made on or after [from] and
  /// before [to], newest first.
  Future<List<PickupRefund>> listFakturRefunds({
    required DateTime from,
    required DateTime to,
    String? orderId,
  });

  /// Warehouse stores (auto-picklist) available for "Send to warehouse".
  Future<List<PickupWarehouseStore>> listWarehouseStores();

  /// Sends free waiting quantity to a warehouse picklist linked to its sale
  /// line. Quantities are smallest-unit milliunits. The line counts as
  /// collected only when the warehouse ticks it taken.
  Future<void> sendToWarehouse({
    required String saleId,
    required Map<String, int> quantitiesMilliunits,
    required String warehouseStoreId,
    required String userId,
  });
}
