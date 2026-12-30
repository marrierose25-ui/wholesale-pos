import '../../shared/cost_math.dart';

/// Salesman: loads that are sold outside the shop's own stock.
/// Nothing here touches products, stores or sales. Only its cash payments go
/// into the drawer.
int _int(Object? v) => (v as num?)?.toInt() ?? 0;
DateTime? _date(Object? v) =>
    v == null || v == '' ? null : DateTime.parse(v as String).toLocal();
DateTime _day(Object? v) => _date(v) ?? DateTime.now();

/// One load ("batch"). The bought price is not here on purpose: see
/// [SalesmanBook.costs].
class SalesmanItem {
  final String id;
  final String baseName;
  final int batchNo;
  final String name;
  final String unit;
  final int sellingPriceMinorUnits;

  /// The quantity that came.
  final int quantityMilliunits;
  final DateTime cameAt;

  const SalesmanItem({
    required this.id,
    required this.baseName,
    required this.batchNo,
    required this.name,
    required this.unit,
    required this.sellingPriceMinorUnits,
    required this.quantityMilliunits,
    required this.cameAt,
  });

  factory SalesmanItem.fromMap(Map<String, Object?> m) => SalesmanItem(
    id: m['id'] as String,
    baseName: m['base_name'] as String,
    batchNo: _int(m['batch_no']),
    name: m['name'] as String,
    unit: m['unit'] as String,
    sellingPriceMinorUnits: _int(m['selling_price_minor_units']),
    quantityMilliunits: _int(m['quantity_milliunits']),
    cameAt: _day(m['came_at']),
  );
}

class SalesmanCustomer {
  final String id;
  final String name;
  final String? phone;

  const SalesmanCustomer({required this.id, required this.name, this.phone});

  factory SalesmanCustomer.fromMap(Map<String, Object?> m) => SalesmanCustomer(
    id: m['id'] as String,
    name: m['name'] as String,
    phone: m['phone'] as String?,
  );
}

class SalesmanPayment {
  final String id;
  final String saleId;

  /// CASH or BANK.
  final String method;
  final String? bankName;
  final int amountMinorUnits;
  final DateTime createdAt;
  final String? createdByName;

  /// PENDING while a cashier's payment waits for the owner, then APPROVED or
  /// REJECTED. Null for a payment the owner entered.
  final String? status;
  final DateTime? undoneAt;
  final String? undoneBy;

  const SalesmanPayment({
    this.id = '',
    required this.saleId,
    required this.method,
    this.bankName,
    required this.amountMinorUnits,
    required this.createdAt,
    this.createdByName,
    this.status,
    this.undoneAt,
    this.undoneBy,
  });

  /// Only these are money received.
  bool get counts => undoneAt == null && (status == null || status == 'APPROVED');
  bool get isWaiting => undoneAt == null && status == 'PENDING';

  factory SalesmanPayment.fromMap(Map<String, Object?> m) => SalesmanPayment(
    id: m['id'] as String? ?? '',
    saleId: m['sale_id'] as String,
    method: m['method'] as String,
    bankName: m['bank_name'] as String?,
    amountMinorUnits: _int(m['amount_minor_units']),
    createdAt: _day(m['created_at']),
    createdByName: m['created_by_name'] as String?,
    status: m['status'] as String?,
    undoneAt: _date(m['undone_at']),
    undoneBy: m['undone_by'] as String?,
  );
}

class SalesmanReturn {
  final String id;
  final String saleId;
  final int quantityMilliunits;
  final int cashMinorUnits;
  final int bankMinorUnits;
  final String? bankName;
  final String reason;
  final String createdBy;
  final DateTime createdAt;

  const SalesmanReturn({required this.id, required this.saleId,
    required this.quantityMilliunits, required this.cashMinorUnits,
    required this.bankMinorUnits, this.bankName, required this.reason,
    required this.createdBy, required this.createdAt});

  factory SalesmanReturn.fromMap(Map<String, Object?> m) => SalesmanReturn(
    id: m['id'] as String, saleId: m['sale_id'] as String,
    quantityMilliunits: _int(m['quantity_milliunits']),
    cashMinorUnits: _int(m['cash_minor_units']), bankMinorUnits: _int(m['bank_minor_units']),
    bankName: m['bank_name'] as String?, reason: m['reason'] as String,
    createdBy: m['created_by'] as String, createdAt: _day(m['created_at']),
  );
}

class SalesmanAdjustment {
  final String itemId;
  final int deltaMilliunits;
  final String reason;
  final DateTime createdAt;

  const SalesmanAdjustment({
    required this.itemId,
    required this.deltaMilliunits,
    required this.reason,
    required this.createdAt,
  });

  factory SalesmanAdjustment.fromMap(Map<String, Object?> m) =>
      SalesmanAdjustment(
        itemId: m['item_id'] as String,
        deltaMilliunits: _int(m['delta_milliunits']),
        reason: m['reason'] as String? ?? '',
        createdAt: _day(m['created_at']),
      );
}

class SalesmanSale {
  final String id;
  final int saleNo;
  final String itemId;
  final String itemName;
  final String unit;
  final String customerId;
  final String customerName;
  final int quantityMilliunits;
  final int unitPriceMinorUnits;
  final DateTime createdAt;
  final String? createdByName;
  final DateTime? releasedAt;
  final DateTime? givenAt;
  final DateTime? cancelledAt;
  final List<SalesmanPayment> payments;
  final List<SalesmanReturn> returns;
  final int refundCashMinorUnits;
  final int refundBankMinorUnits;
  final String? refundBankName;

  const SalesmanSale({
    required this.id,
    required this.saleNo,
    required this.itemId,
    required this.itemName,
    required this.unit,
    required this.customerId,
    required this.customerName,
    required this.quantityMilliunits,
    required this.unitPriceMinorUnits,
    required this.createdAt,
    this.createdByName,
    this.releasedAt,
    this.givenAt,
    this.cancelledAt,
    this.payments = const [],
    this.returns = const [],
    this.refundCashMinorUnits = 0,
    this.refundBankMinorUnits = 0,
    this.refundBankName,
  });

  /// A row of `salesman_sales` joined with `item_name`, `unit` and
  /// `customer_name`.
  factory SalesmanSale.fromMap(
    Map<String, Object?> m, {
    List<SalesmanPayment> payments = const [],
    List<SalesmanReturn> returns = const [],
  }) => SalesmanSale(
    id: m['id'] as String,
    saleNo: _int(m['sale_no']),
    itemId: m['item_id'] as String,
    itemName: m['item_name'] as String? ?? '',
    unit: m['unit'] as String? ?? '',
    customerId: m['customer_id'] as String,
    customerName: m['customer_name'] as String? ?? '',
    quantityMilliunits: _int(m['quantity_milliunits']),
    unitPriceMinorUnits: _int(m['unit_price_minor_units']),
    createdAt: _day(m['created_at']),
    createdByName: m['created_by_name'] as String?,
    releasedAt: _date(m['released_at']),
    givenAt: _date(m['given_at']),
    cancelledAt: _date(m['cancelled_at']),
    payments: payments,
    returns: returns,
    refundCashMinorUnits: _int(m['refund_cash_minor_units']),
    refundBankMinorUnits: _int(m['refund_bank_minor_units']),
    refundBankName: m['refund_bank_name'] as String?,
  );

  String get numberLabel => 'S-${saleNo.toString().padLeft(5, '0')}';
  bool get isCancelled => cancelledAt != null;
  int get total => SalesmanMath.amount(quantityMilliunits, unitPriceMinorUnits);
  int paidBy(String method) => payments.fold(
    0,
    (sum, p) => p.counts && p.method == method ? sum + p.amountMinorUnits : sum,
  );
  int get paid => paidBy('CASH') + paidBy('BANK');

  /// A cancelled sale has nothing left to approve.
  Iterable<SalesmanPayment> get waitingPayments =>
      isCancelled ? const [] : payments.where((p) => p.isWaiting);
  int get waiting =>
      waitingPayments.fold(0, (sum, p) => sum + p.amountMinorUnits);

  /// What a new payment may still bring.
  int get payable => remaining - waiting;
  int get returnedMilliunits => returns.fold(0, (sum, r) => sum + r.quantityMilliunits);
  int get returnableMilliunits => givenAt == null || isCancelled
      ? 0
      : quantityMilliunits - returnedMilliunits;

  /// Validate a return before calculating its refund.
  void checkReturn(int quantity, String reason) {
    if (givenAt == null || isCancelled) {
      throw Exception('The goods are not given yet.');
    }
    if (quantity <= 0) throw Exception('Write the quantity.');
    if (reason.trim().isEmpty) throw Exception('Write the reason.');
    if (quantity > returnableMilliunits) {
      final amount = (returnableMilliunits / 1000).toStringAsFixed(3)
          .replaceFirst(RegExp(r'\.?0+$'), '');
      throw Exception('The customer has only $amount $unit.');
    }
  }
  int get moneyBack => refundCashMinorUnits + refundBankMinorUnits +
      returns.fold(0, (sum, r) => sum + r.cashMinorUnits + r.bankMinorUnits);
  int get remaining => isCancelled ? 0 : SalesmanMath.amount(
      quantityMilliunits - returnedMilliunits, unitPriceMinorUnits) + moneyBack - paid;

  int refundForReturn(int quantity) {
    final kept = quantityMilliunits - returnedMilliunits;
    final difference = SalesmanMath.amount(kept, unitPriceMinorUnits) -
        SalesmanMath.amount(kept - quantity, unitPriceMinorUnits) - remaining;
    return difference > 0 ? difference : 0;
  }
  int get stillOwed => remaining > 0 ? remaining : 0;
  bool get isPaid => remaining <= 0;

  /// Two devices without internet can each take the money of the same sale.
  /// Both stay counted, so the owner has to see it.
  int get paidTooMuch => remaining < 0 ? -remaining : 0;

  bool get canRelease => releasedAt == null && !isCancelled;
  bool get canEdit => givenAt == null && !isCancelled;
  bool get canCancel => canEdit;
  bool get canPay => payable > 0 && !isCancelled;

  /// Given and fully paid: the sale is in history without another press.
  bool get isDone => givenAt != null && isPaid && !isCancelled;

  /// History holds the finished sales and the cancelled ones.
  bool get isHistory => isDone || isCancelled;
}

abstract final class SalesmanMath {
  /// `round_half_up(quantity * price)`: a sale's total, or its cost.
  static int amount(int quantityMilliunits, int priceMinorUnits) =>
      CostMath.scaleByRatio(priceMinorUnits, quantityMilliunits, 1000);

  static String label(String baseName, int batchNo) =>
      batchNo <= 1 ? baseName : '$baseName $batchNo';

  /// The base name and number a new load called [typed] gets next to
  /// [existing] rows (base_name, batch_no, name): Sosi, Sosi 2, Sosi 3.
  static (String, int) nextBatch(
    String typed,
    List<Map<String, Object?>> existing,
  ) {
    bool same(Object? a, String b) =>
        (a as String).toLowerCase() == b.toLowerCase();
    var base = typed.trim();
    var batch = 1;
    for (final row in existing) {
      if (!same(row['base_name'], base)) continue;
      base = row['base_name'] as String;
      final no = _int(row['batch_no']);
      if (no >= batch) batch = no + 1;
    }
    while (existing.any((row) => same(row['name'], label(base, batch)))) {
      batch++;
    }
    return (base, batch);
  }
}

/// Totals of one item, or of all items together.
class SalesmanTotals {
  final int cameMilliunits;
  final int soldMilliunits;
  final int adjustedMilliunits;
  final int salesMinor;

  /// Null while a bought price is unknown on this device: shown as "–".
  final int? profitMinor;
  final int? stockValueMinor;
  final int saleCount;

  /// What customers still have to pay.
  final int notPaidMinor;

  const SalesmanTotals({
    this.cameMilliunits = 0,
    this.soldMilliunits = 0,
    this.adjustedMilliunits = 0,
    this.salesMinor = 0,
    this.profitMinor = 0,
    this.stockValueMinor = 0,
    this.saleCount = 0,
    this.notPaidMinor = 0,
  });

  int get leftMilliunits =>
      cameMilliunits + adjustedMilliunits - soldMilliunits;

  /// All goods sold and all money in. A load oversold by two offline tills
  /// is not finished.
  bool get isFinished => leftMilliunits == 0 && notPaidMinor == 0;

  SalesmanTotals operator +(SalesmanTotals o) => SalesmanTotals(
    cameMilliunits: cameMilliunits + o.cameMilliunits,
    soldMilliunits: soldMilliunits + o.soldMilliunits,
    adjustedMilliunits: adjustedMilliunits + o.adjustedMilliunits,
    salesMinor: salesMinor + o.salesMinor,
    profitMinor: profitMinor == null || o.profitMinor == null
        ? null
        : profitMinor! + o.profitMinor!,
    stockValueMinor: stockValueMinor == null || o.stockValueMinor == null
        ? null
        : stockValueMinor! + o.stockValueMinor!,
    saleCount: saleCount + o.saleCount,
    notPaidMinor: notPaidMinor + o.notPaidMinor,
  );
}

/// Everything the Salesman pages show, read in one go. Every number is
/// computed from the rows; nothing is stored.
class SalesmanBook {
  final List<SalesmanItem> items;
  final List<SalesmanCustomer> customers;
  final List<SalesmanSale> sales;
  final List<SalesmanAdjustment> adjustments;

  /// Bought price per item id. Filled for an owner only.
  final Map<String, int> costs;

  const SalesmanBook({
    this.items = const [],
    this.customers = const [],
    this.sales = const [],
    this.adjustments = const [],
    this.costs = const {},
  });

  /// Raw rows, as SQLite and the server both return them.
  factory SalesmanBook.fromRows(Map<String, Object?> json) {
    List<Map<String, Object?>> rows(String key) => [
      for (final r in (json[key] as List? ?? const []))
        Map<String, Object?>.from(r as Map),
    ];
    final paid = <String, List<SalesmanPayment>>{};
    for (final r in rows('payments')) {
      final p = SalesmanPayment.fromMap(r);
      (paid[p.saleId] ??= []).add(p);
    }
    final returned = <String, List<SalesmanReturn>>{};
    for (final r in rows('returns')) {
      final value = SalesmanReturn.fromMap(r);
      (returned[value.saleId] ??= []).add(value);
    }
    return SalesmanBook(
      items: [for (final r in rows('items')) SalesmanItem.fromMap(r)],
      customers: [
        for (final r in rows('customers')) SalesmanCustomer.fromMap(r),
      ],
      sales: [
        for (final r in rows('sales'))
          SalesmanSale.fromMap(r, payments: paid[r['id']] ?? const [],
              returns: returned[r['id']] ?? const []),
      ],
      adjustments: [
        for (final r in rows('adjustments')) SalesmanAdjustment.fromMap(r),
      ],
      costs: {
        for (final r in rows('costs'))
          r['id'] as String: _int(r['bought_price_minor_units']),
      },
    );
  }

  SalesmanItem item(String id) => items.firstWhere((i) => i.id == id);
  SalesmanSale sale(String id) => sales.firstWhere((s) => s.id == id);
  List<SalesmanSale> salesOf(String itemId) =>
      sales.where((s) => s.itemId == itemId).toList();
  List<SalesmanAdjustment> adjustmentsOf(String itemId) =>
      adjustments.where((a) => a.itemId == itemId).toList();

  Iterable<SalesmanSale> get _live => sales.where((s) => !s.isCancelled);

  SalesmanTotals totalsOf(SalesmanItem item) {
    final cost = costs[item.id];
    final live = _live.where((s) => s.itemId == item.id).toList();
    final sold = live.fold(0, (sum, s) => sum + s.quantityMilliunits - s.returnedMilliunits);
    final adjusted = adjustmentsOf(
      item.id,
    ).fold(0, (sum, a) => sum + a.deltaMilliunits);
    final left = item.quantityMilliunits + adjusted - sold;
    return SalesmanTotals(
      cameMilliunits: item.quantityMilliunits,
      soldMilliunits: sold,
      adjustedMilliunits: adjusted,
      salesMinor: live.fold(0, (sum, s) => sum + SalesmanMath.amount(
          s.quantityMilliunits - s.returnedMilliunits, s.unitPriceMinorUnits)),
      profitMinor: cost == null
          ? null
          : live.fold<int>(
              0,
              (sum, s) =>
                  sum +
                  SalesmanMath.amount(s.quantityMilliunits - s.returnedMilliunits, s.unitPriceMinorUnits) -
                  SalesmanMath.amount(s.quantityMilliunits - s.returnedMilliunits, cost),
            ),
      stockValueMinor: cost == null
          ? null
          : SalesmanMath.amount(left < 0 ? 0 : left, cost),
      saleCount: live.length,
      notPaidMinor: live.fold(0, (sum, s) => sum + s.stillOwed),
    );
  }

  int leftOf(SalesmanItem item) => totalsOf(item).leftMilliunits;

  SalesmanTotals get all => items.fold(
    const SalesmanTotals(),
    (sum, item) => sum + totalsOf(item),
  );

  int get notPaidMinor => _live.fold(0, (sum, s) => sum + s.stillOwed);
  int get notPaidCount => _live.where((s) => !s.isPaid).length;
  int received(String method) => sales.fold(0, (sum, sale) {
    if (sale.isCancelled && sale.moneyBack == 0) return sum;
    final refunded = method == 'CASH'
        ? sale.refundCashMinorUnits + sale.returns.fold<int>(0, (n, r) => n + r.cashMinorUnits)
        : method == 'BANK'
        ? sale.refundBankMinorUnits + sale.returns.fold<int>(0, (n, r) => n + r.bankMinorUnits)
        : 0;
    return sum + sale.paidBy(method) - refunded;
  });
}
