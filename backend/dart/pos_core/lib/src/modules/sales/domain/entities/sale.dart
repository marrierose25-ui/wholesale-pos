import 'sale_item.dart';
import 'sale_payment.dart';

class Sale {
  final String id;
  final String receiptNumber;
  final String cashierId;
  final String deviceId;
  final String shiftId;
  final String? customerName;

  /// The credit customer this sale's loan portion is booked against.
  /// Null for cash/bank sales and for loans recorded before the credit
  /// directory existed (those still carry [customerName] as free text).
  final String? customerId;
  final String paymentMethod;

  /// The customer will collect part or all of this sale later. The full
  /// line quantity still leaves stock at sale time; PICKUP rows record what
  /// the customer has actually taken.
  final bool collectLater;
  final int subtotalMinorUnits;
  final int discountMinorUnits;
  final int totalMinorUnits;
  final int amountPaidMinorUnits;
  final int changeMinorUnits;
  final String status;
  final String? voidReason;
  final DateTime? voidedAt;
  final String? voidedBy;
  final String? voidedShiftId;

  /// Money given back when the sale was voided, and the bank of the bank part.
  final int refundCashMinorUnits;
  final int refundBankMinorUnits;
  final String? refundBankName;
  final DateTime createdAt;
  final DateTime? syncedAt;

  /// Username of the cashier who recorded the sale. Hydrated from the users
  /// table for display only; never persisted on the sale row itself.
  final String? cashierName;

  /// True when a cashier has filed a not-yet-actioned void request against this
  /// sale. Hydrated from `void_requests` for display only; never persisted on
  /// the sale row itself.
  final bool hasPendingVoidRequest;

  /// Derived at read time: the `updated_at` of the completed warehouse
  /// picklist auto-generated for this sale (stores with `autoPicklist`
  /// enabled). Null while no linked picklist is COMPLETED.
  final DateTime? warehouseFulfilledAt;

  /// How many times the sale was edited (0 = never). The receipt
  /// number stays; history shows an "Edited" tag when this is > 0.
  final int editCount;

  /// When the latest edit happened (null when never edited).
  final DateTime? editedAt;

  final List<SaleItem> items;

  /// Tender allocation for mixed payments. Empty for sales written before
  /// the `sale_payments` table existed — those are read through the flat
  /// `paymentMethod`/`amountPaidMinorUnits` header fields instead.
  final List<SalePayment> payments;
  final Map<String, int> refundsByMethodMinorUnits;

  Sale({
    required this.id,
    required this.receiptNumber,
    required this.cashierId,
    required this.deviceId,
    required this.shiftId,
    this.customerName,
    this.customerId,
    this.paymentMethod = 'CASH',
    this.collectLater = false,
    required this.subtotalMinorUnits,
    required this.discountMinorUnits,
    required this.totalMinorUnits,
    required this.amountPaidMinorUnits,
    required this.changeMinorUnits,
    this.status = 'COMPLETED',
    this.voidReason,
    this.voidedAt,
    this.voidedBy,
    this.voidedShiftId,
    this.refundCashMinorUnits = 0,
    this.refundBankMinorUnits = 0,
    this.refundBankName,
    required this.createdAt,
    this.syncedAt,
    this.cashierName,
    this.hasPendingVoidRequest = false,
    this.warehouseFulfilledAt,
    this.editCount = 0,
    this.editedAt,
    required this.items,
    this.payments = const [],
    this.refundsByMethodMinorUnits = const {},
  });

  int get refundedMinorUnits => refundsByMethodMinorUnits.values.fold(0, (a, b) => a + b);
  int get revenueAfterRefundsMinorUnits => (totalMinorUnits - refundedMinorUnits).clamp(0, totalMinorUnits);
  int refundedBy(String method) => refundsByMethodMinorUnits[method] ?? 0;
  int get loanAfterRefundsMinorUnits => (loanMinorUnits - refundedBy('LOAN')).clamp(0, loanMinorUnits);

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'receipt_number': receiptNumber,
      'cashier_id': cashierId,
      'device_id': deviceId,
      'shift_id': shiftId,
      'customer_name': customerName,
      'customer_id': customerId,
      'payment_method': paymentMethod,
      'collect_later': collectLater ? 1 : 0,
      'subtotal_minor_units': subtotalMinorUnits,
      'discount_minor_units': discountMinorUnits,
      'total_minor_units': totalMinorUnits,
      'amount_paid_minor_units': amountPaidMinorUnits,
      'change_minor_units': changeMinorUnits,
      'status': status,
      'void_reason': voidReason,
      'voided_at': voidedAt?.toIso8601String(),
      'voided_by': voidedBy,
      'voided_shift_id': voidedShiftId,
      'refund_cash_minor_units': refundCashMinorUnits,
      'refund_bank_minor_units': refundBankMinorUnits,
      'refund_bank_name': refundBankName,
      'created_at': createdAt.toIso8601String(),
      'synced_at': syncedAt?.toIso8601String(),
    };
  }

  /// Cash + bank actually collected at the till (the loan portion is credit,
  /// not money received). Falls back to the header fields for sales that
  /// predate `sale_payments`.
  int get collectedMinorUnits {
    if (payments.isEmpty) {
      return paymentMethod == 'CASH' || paymentMethod == 'BANK'
          ? totalMinorUnits
          : 0;
    }
    var collected = 0;
    for (final payment in payments) {
      if (payment.method == 'CASH' || payment.method == 'BANK') {
        collected += payment.amountMinorUnits;
      }
    }
    return collected;
  }

  /// True once the sale has been edited at least once.
  bool get isEdited => editCount > 0;

  /// The outstanding credit portion of this sale (0 when fully paid).
  int get loanMinorUnits {
    if (payments.isEmpty) {
      return paymentMethod == 'LOAN' ? totalMinorUnits : 0;
    }
    var loan = 0;
    for (final payment in payments) {
      if (payment.method == 'LOAN') loan += payment.amountMinorUnits;
    }
    return loan;
  }
}
