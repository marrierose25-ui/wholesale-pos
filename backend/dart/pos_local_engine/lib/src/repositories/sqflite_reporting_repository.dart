import 'package:sqflite/sqflite.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/register.dart';
import 'package:pos_core/reporting.dart';
import 'feature_gate.dart';
import 'sqflite_shift_repository.dart';

class SqfliteReportingRepository implements ReportingRepository {
  final Database _db;

  SqfliteReportingRepository(this._db);

  /// Minor units one sale actually collected through [method] ('CASH' or
  /// 'BANK'). Sales with `sale_payments` rows use their tender amounts;
  /// older sales fall back to the header, where a CASH/BANK sale collected
  /// its full total and anything else collected nothing. The loan portion
  /// of a mixed sale is credit, never collected money.
  static String _tenderSql(String method) =>
      'COALESCE('
      '(SELECT SUM(sp.amount_minor_units) FROM sale_payments sp '
      'WHERE sp.sale_id = sales.id AND sp.method = \'$method\'), '
      'CASE WHEN sales.payment_method = \'$method\' '
      'THEN sales.total_minor_units ELSE 0 END)';

  /// Cash + bank collected on one sale row — the revenue figure.
  static final String _collectedSql =
      '(${_tenderSql('CASH')} + ${_tenderSql('BANK')})';

  @override
  Future<List<Map<String, dynamic>>> getRevenueTrend(
    DateRange period, {
    String? userId,
  }) async {
    await requireFeature(_db, userId, feature: 'dashboard');
    final args = [
      period.start.toIso8601String(),
      period.end.toIso8601String(),
    ];
    final salesRows = await _db.rawQuery(
      '''
      SELECT substr(created_at, 1, 10) AS day,
        COUNT(*) AS count,
        COALESCE(SUM(sales.total_minor_units - COALESCE((SELECT SUM(pk.refund_minor_units) FROM sale_pickups pk WHERE pk.sale_id = sales.id AND pk.kind = 'CANCEL'), 0)), 0) AS total
      FROM sales
      WHERE status = 'COMPLETED'
        AND ${notDemoOperator('cashier_id')}
        AND created_at >= ? AND created_at < ?
      GROUP BY day
      ORDER BY day ASC
    ''',
      args,
    );
    // Round 5 A14: faktur items totals per day on checked_at, +1 count each.
    final fakturRows = await _db.rawQuery('''
      SELECT substr(o.checked_at, 1, 10) AS day,
        COUNT(DISTINCT o.id) AS count,
        COALESCE(SUM(line_totals.items_total), 0) AS total
      FROM bulk_orders o
      JOIN (
        SELECT l.order_id AS order_id,
               SUM(((l.quantity_milliunits - l.cancelled_milliunits)
                    * l.unit_price_minor_units + 500) / 1000) AS items_total
        FROM bulk_order_lines l
        WHERE l.deleted_at IS NULL
          AND l.quantity_milliunits > l.cancelled_milliunits
        GROUP BY l.order_id
      ) line_totals ON line_totals.order_id = o.id
      WHERE o.checked_at IS NOT NULL
        AND o.checked_at >= ? AND o.checked_at < ?
        AND ${notDemoOperator('o.created_by')}
      GROUP BY day
    ''', args);
    final merged = <String, Map<String, dynamic>>{};
    for (final r in [...salesRows, ...fakturRows]) {
      final day = r['day'] as String;
      final count = (r['count'] as num?)?.toInt() ?? 0;
      final total = (r['total'] as num?)?.toInt() ?? 0;
      final existing = merged[day];
      if (existing == null) {
        merged[day] = {'day': day, 'count': count, 'total': total};
      } else {
        existing['count'] = (existing['count'] as int) + count;
        existing['total'] = (existing['total'] as int) + total;
      }
    }
    final days = merged.keys.toList()..sort();
    return [for (final d in days) merged[d]!];
  }

  @override
  Future<Map<String, int>> getDashboardStats({
    String? userId,
    DateRange? period,
  }) async {
    await requireFeature(_db, userId, feature: 'dashboard');
    final range = period ?? DateRange.today();
    final rangeArgs = [
      range.start.toIso8601String(),
      range.end.toIso8601String(),
    ];
    // Every figure below shares one filter, so the dashboard, its void count and
    // its pending approvals all speak about the real shop only.
    final completed =
        "created_at >= ? AND created_at < ? AND status = 'COMPLETED' "
        'AND ${notDemoOperator('cashier_id')}';

    // Count every completed sale (loans included); sum money only from the
    // tenders that actually collected it (cash + bank rows, with the header
    // fallback for pre-v35 sales).
    final revenueRow = await _db.rawQuery('''
      SELECT COUNT(*) AS count,
             COALESCE(SUM(sales.total_minor_units - COALESCE((SELECT SUM(pk.refund_minor_units) FROM sale_pickups pk WHERE pk.sale_id = sales.id AND pk.kind = 'CANCEL'), 0)), 0) AS total
      FROM sales
      WHERE $completed
    ''', rangeArgs);

    final cashRow = await _db.rawQuery('''
      SELECT COALESCE(SUM(${_tenderSql('CASH')}), 0) AS total
      FROM sales WHERE $completed AND payment_method <> 'LOAN'
    ''', rangeArgs);

    final bankRow = await _db.rawQuery('''
      SELECT COALESCE(SUM(${_tenderSql('BANK')}), 0) AS total
      FROM sales WHERE $completed AND payment_method <> 'LOAN'
    ''', rangeArgs);
    final cashRefundRow = await _db.rawQuery("SELECT COALESCE(SUM(pk.refund_minor_units),0) AS total FROM sale_pickups pk JOIN sales s ON s.id=pk.sale_id WHERE pk.kind='CANCEL' AND pk.refund_method='CASH' AND s.status='COMPLETED' AND ${notDemoOperator('s.cashier_id')} AND pk.created_at >= ? AND pk.created_at < ?", rangeArgs);
    final bankRefundRow = await _db.rawQuery("SELECT COALESCE(SUM(pk.refund_minor_units),0) AS total FROM sale_pickups pk JOIN sales s ON s.id=pk.sale_id WHERE pk.kind='CANCEL' AND pk.refund_method='BANK' AND s.status='COMPLETED' AND ${notDemoOperator('s.cashier_id')} AND pk.created_at >= ? AND pk.created_at < ?", rangeArgs);

    // Round 5 A14: faktur payments (cash / bank) made in the range add to
    // the collected tiles; refunds subtract.
    Future<int> fakturPayments(String method) async {
      final rows = await _db.rawQuery('''
        SELECT COALESCE(SUM(CASE WHEN p.kind = 'PAYMENT'
                                 THEN p.amount_minor_units
                                 ELSE -p.amount_minor_units END), 0) AS total
        FROM bulk_order_payments p
        JOIN bulk_orders o ON o.id = p.order_id
        WHERE p.method = ?
          AND p.created_at >= ? AND p.created_at < ?
          AND ${notDemoOperator('o.created_by')}
      ''', [method, ...rangeArgs]);
      return (rows.first['total'] as num?)?.toInt() ?? 0;
    }

    // Sales rung up in the period that were later voided.
    final voidRow = await _db.rawQuery('''
      SELECT COUNT(*) AS count FROM sales
      WHERE status = 'VOIDED' AND ${notDemoOperator('cashier_id')}
        AND created_at >= ? AND created_at < ?
    ''', rangeArgs);

    // Cashier void requests still awaiting an owner's decision.
    final pendingRow = await _db.rawQuery('''
      SELECT COUNT(*) AS count
      FROM void_requests vr
      JOIN sales s ON vr.sale_id = s.id
      WHERE vr.status = 'PENDING'
        AND ${notDemoOperator('s.cashier_id')}
        AND s.created_at >= ? AND s.created_at < ?
    ''', rangeArgs);

    final shiftResult = await _db.query(
      'shifts',
      where: 'status = ?',
      whereArgs: ['OPEN'],
      limit: 1,
    );
    int expectedCash = 0;
    if (shiftResult.isNotEmpty) {
      final shift = Shift.fromMap(shiftResult.first);
      try {
        final summary = await SqfliteShiftRepository(_db)
            .getShiftSummary(shift, userId: userId);
        expectedCash = summary['expected_cash']!;
      } catch (_) {
        // Shift summary requires the register tick. A staff account with only
        // dashboard access still gets revenue stats; expected cash stays 0.
      }
    }

    // F2 bulk orders checked in the range: their items total is revenue and
    // each order counts as one sale. Workers' price is excluded.
    final bulkRow = await _db.rawQuery('''
      SELECT COUNT(DISTINCT o.id) AS count,
             COALESCE(SUM(line_totals.items_total), 0) AS total
      FROM bulk_orders o
      JOIN (
        SELECT l.order_id AS order_id,
               SUM(((l.quantity_milliunits - l.cancelled_milliunits)
                    * l.unit_price_minor_units + 500) / 1000) AS items_total
        FROM bulk_order_lines l
        WHERE l.deleted_at IS NULL
          AND l.quantity_milliunits > l.cancelled_milliunits
        GROUP BY l.order_id
      ) line_totals ON line_totals.order_id = o.id
      WHERE o.checked_at IS NOT NULL
        AND o.checked_at >= ? AND o.checked_at < ?
        AND ${notDemoOperator('o.created_by')}
    ''', rangeArgs);

    final salesCount = revenueRow.first['count'] as int;
    final revenue = revenueRow.first['total'] as int;
    final bulkCount = (bulkRow.first['count'] as num?)?.toInt() ?? 0;
    final bulkRevenue = (bulkRow.first['total'] as num?)?.toInt() ?? 0;

    return {
      'revenue': revenue + bulkRevenue,
      'sales_count': salesCount + bulkCount,
      'cash_revenue':
          (cashRow.first['total'] as int) - (cashRefundRow.first['total'] as int) + await fakturPayments('CASH'),
      'bank_revenue':
          (bankRow.first['total'] as int) - (bankRefundRow.first['total'] as int) + await fakturPayments('BANK'),
      'average_sale': salesCount + bulkCount == 0
          ? 0
          : (revenue + bulkRevenue) ~/ (salesCount + bulkCount),
      'expected_cash': expectedCash,
      'is_shift_open': shiftResult.isEmpty ? 0 : 1,
      'void_count': voidRow.first['count'] as int,
      'pending_void_requests': pendingRow.first['count'] as int,
    };
  }

  @override
  Future<List<Map<String, dynamic>>> getAuditLogs({
    String? userId,
    int limit = 500,
  }) async {
    await requireFeature(_db, userId, feature: 'audit');
    return _db.rawQuery(
      '''
      SELECT audit_logs.action, audit_logs.details, audit_logs.created_at, users.username
      FROM audit_logs
      LEFT JOIN users ON audit_logs.user_id = users.id
      ORDER BY audit_logs.created_at DESC
      LIMIT ?
      ''',
      [limit],
    );
  }

  @override
  Future<int> getTodayRevenue({String? userId}) async {
    final stats = await getDashboardStats(userId: userId);
    return stats['revenue']!;
  }

  @override
  Future<List<Map<String, dynamic>>> getProductSalesSummary({
    String? userId,
    DateRange? period,
  }) async {
    await requireFeature(
      _db,
      userId,
      feature: 'reports',
      aliases: const ['dashboard'],
    );
    final rangeArgs = period == null
        ? <dynamic>[]
        : [period.start.toIso8601String(), period.end.toIso8601String()];
    final rangeClause = period == null
        ? ''
        : ' AND sales.created_at >= ? AND sales.created_at < ?';
    // MU-03: lines billed in different units of one product (2 Carton +
    // 5 Piece) are summed in smallest-unit milliunits, never as raw billed
    // quantities, and the total is labelled with the smallest unit.
    // Round 5 A14: credit sales count like the dashboard revenue, and live
    // faktur lines are unioned in (smallest-unit qty, line total rounded
    // half up per line).
    final rows = await _db.rawQuery('''
      SELECT product_name_snapshot,
        COALESCE(SUM(total_qty_milliunits), 0) AS total_qty_milliunits,
        COUNT(*) AS line_count,
        COALESCE(SUM(line_total), 0) AS total_revenue,
        MAX(product_id) AS product_id
      FROM (
        SELECT si.product_name_snapshot AS product_name_snapshot,
          CASE
            WHEN si.billing_quantity_milliunits IS NULL THEN 0
            WHEN COALESCE(si.unit_factor_milliunits, 1000) IN (0, 1000)
              THEN si.billing_quantity_milliunits
            ELSE (si.billing_quantity_milliunits
                  * si.unit_factor_milliunits + 500) / 1000
          END - COALESCE((SELECT SUM(pk.quantity_milliunits) FROM sale_pickups pk WHERE pk.sale_id = si.sale_id AND pk.sale_item_id = si.id AND pk.kind = 'CANCEL'), 0) AS total_qty_milliunits,
          si.line_total_minor_units - COALESCE((SELECT SUM(pk.refund_minor_units)
            FROM sale_pickups pk WHERE pk.sale_id = si.sale_id AND pk.sale_item_id = si.id AND pk.kind = 'CANCEL'), 0) AS line_total,
          si.product_id AS product_id
        FROM sale_items si
        JOIN sales ON si.sale_id = sales.id
        WHERE sales.status = 'COMPLETED'
          AND ${notDemoOperator('sales.cashier_id')}$rangeClause
        UNION ALL
        SELECT l.product_name_snapshot,
          CASE
            WHEN COALESCE(l.unit_factor_milliunits, 1000) IN (0, 1000)
              THEN l.quantity_milliunits - l.cancelled_milliunits
            ELSE ((l.quantity_milliunits - l.cancelled_milliunits)
                  * l.unit_factor_milliunits + 500) / 1000
          END,
          ((l.quantity_milliunits - l.cancelled_milliunits)
            * l.unit_price_minor_units + 500) / 1000,
          l.product_id
        FROM bulk_order_lines l
        JOIN bulk_orders o ON o.id = l.order_id
        WHERE o.checked_at IS NOT NULL
          AND l.deleted_at IS NULL
          AND l.quantity_milliunits > l.cancelled_milliunits
          AND ${notDemoOperator('o.created_by')}
          ${period == null ? '' : 'AND o.checked_at >= ? AND o.checked_at < ?'}
      ) lines
      GROUP BY product_name_snapshot
      ORDER BY total_revenue DESC
    ''', [...rangeArgs, ...rangeArgs]);
    final productIds = {
      for (final row in rows)
        if (row['product_id'] != null) row['product_id'] as String,
    };
    final units = <String, String>{};
    if (productIds.isNotEmpty) {
      final placeholders = List.filled(productIds.length, '?').join(',');
      final products = await _db.query(
        'products',
        columns: ['id', 'unit', 'pack_units_json'],
        where: 'id IN ($placeholders)',
        whereArgs: productIds.toList(),
      );
      for (final product in products) {
        final packUnits = Product.packUnitsFromJson(product['pack_units_json']);
        final smallest = packUnits.isEmpty
            ? product['unit'] as String?
            : packUnits.last.unit;
        if (smallest != null && smallest.trim().isNotEmpty) {
          units[product['id'] as String] = smallest;
        }
      }
    }
    return [
      for (final row in rows)
        {
          'product_name_snapshot': row['product_name_snapshot'],
          'total_qty_milliunits': row['total_qty_milliunits'],
          'line_count': row['line_count'],
          'total_revenue': row['total_revenue'],
          'unit': units[row['product_id']],
        },
    ];
  }

  // -------------------------------------------------------------------
  // Task 2.1 — F4 reporting.
  //
  // Every figure below follows the reporting contract exactly:
  //  * revenue is the line total minus the line's share of the header
  //    discount ([DiscountAllocation], the same rule the server SQL uses);
  //  * cost is [CostMath.valueMinor] over the line's smallest-unit quantity
  //    and its `unit_cost_mm` snapshot;
  //  * a line with no snapshot adds revenue, counts as a missing-cost line
  //    and is left out of profit;
  //  * profit exists only from `profit_tracking_started_at` onwards;
  //  * stock loss is adjustments and stocktakes whose operation carries no
  //    `source_kind` — a transfer is never a loss;
  //  * net profit is gross profit minus stock loss, and Money Tracking is
  //    never part of it.
  // -------------------------------------------------------------------

  static const _trackingKey = 'profit_tracking_started_at';

  @override
  Future<ProfitSummary> profitSummary({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) async {
    await _requireProfitReports(userId);
    final tracking = await _profitTrackingStartedAt();
    final lines = await _revenueLines(
      from: from,
      to: to,
      productId: productId,
      trackingStartedAt: tracking,
    );
    final totals = _ProfitTotals()..addAll(lines);
    final giveawayCost = lines.where((l) => l.giveaway && l.tracked)
        .fold<int>(0, (sum, l) => sum + (l.costMinor ?? 0));
    final tracked = _periodIsTracked(to, tracking);
    final stockLoss = await _stockLossMinor(
      from: from,
      to: to,
      productId: productId,
    );
    return ProfitSummary(
      revenueMinor: totals.revenueMinor,
      costMinor: tracked ? totals.costMinor - giveawayCost : null,
      giveawayCostMinor: giveawayCost,
      grossProfitMinor: tracked ? totals.grossProfitMinor + giveawayCost : null,
      stockLossMinor: stockLoss,
      netProfitMinor: tracked ? totals.grossProfitMinor - stockLoss : null,
      marginBasisPoints: tracked
          ? _basisPoints(totals.grossProfitMinor, totals.costedRevenueMinor)
          : null,
      salesCount: totals.sales.length,
      missingCostLines: tracked ? totals.missingCostLines : 0,
      trackingStartedAt: tracking,
    );
  }

  @override
  Future<List<DailyProfit>> profitByDay({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) async {
    await _requireProfitReports(userId);
    final tracking = await _profitTrackingStartedAt();
    final lines = await _revenueLines(
      from: from,
      to: to,
      productId: productId,
      trackingStartedAt: tracking,
    );
    final dayTotals = <DateTime, _ProfitTotals>{};
    for (final line in lines) {
      (dayTotals[line.day] ??= _ProfitTotals()).add(line);
    }
    final lossesByDay = await _stockLossByDay(
      from: from,
      to: to,
      productId: productId,
    );
    final days = {...dayTotals.keys, ...lossesByDay.keys}.toList()
      ..sort((a, b) => a.compareTo(b));
    return [
      for (final day in days)
        _dailyProfit(
          day: day,
          totals: dayTotals[day] ?? _ProfitTotals(),
          stockLoss: lossesByDay[day] ?? 0,
          tracked: _dayIsTracked(day, tracking),
        ),
    ];
  }

  @override
  Future<List<ItemProfit>> itemProfit({
    required DateTime from,
    required DateTime to,
    required int limit,
    required ItemProfitSort sort,
    String? productId,
    String? userId,
  }) async {
    await _requireProfitReports(userId);
    final tracking = await _profitTrackingStartedAt();
    final lines = await _revenueLines(
      from: from,
      to: to,
      productId: productId,
      trackingStartedAt: tracking,
    );
    final byProduct = <String, _ItemAccumulator>{};
    for (final line in lines) {
      (byProduct[line.productId] ??= _ItemAccumulator(line.productId))
          .add(line);
    }
    final items = byProduct.values.map((acc) => acc.toItemProfit()).toList();
    items.sort((a, b) => _compareItems(a, b, sort));
    if (limit > 0 && items.length > limit) {
      return items.sublist(0, limit);
    }
    return items;
  }

  @override
  Future<InventoryValue> inventoryValue({
    String? storeId,
    String? userId,
  }) async {
    await _requireProfitReports(userId);
    final rows = await _db.rawQuery('''
      SELECT si.on_hand_milliunits AS on_hand,
             p.avg_cost_mm AS avg_cost_mm
      FROM store_inventory si
      JOIN products p ON p.id = si.product_id
      WHERE si.deleted_at IS NULL
        ${storeId == null ? '' : 'AND si.store_id = ?'}
    ''', [if (storeId != null) storeId]);
    var totalValue = 0;
    var missingCost = 0;
    for (final row in rows) {
      final cost = (row['avg_cost_mm'] as num?)?.toInt();
      if (cost == null) {
        missingCost += 1;
        continue;
      }
      final onHand = (row['on_hand'] as num?)?.toInt() ?? 0;
      totalValue += CostMath.valueMinor(onHand, cost);
    }
    return InventoryValue(
      totalValueMinor: totalValue,
      itemCount: rows.length,
      missingCostItems: missingCost,
    );
  }

  @override
  Future<List<StockLossRow>> stockLosses({
    required DateTime from,
    required DateTime to,
    String? userId,
  }) async {
    await _requireProfitReports(userId);
    final movements = await _stockLossMovements(from: from, to: to);
    final byProduct = <String, _LossAccumulator>{};
    for (final movement in movements) {
      (byProduct[movement.productId] ??=
              _LossAccumulator(movement.productId, movement.productName))
          .add(movement);
    }
    final rows = byProduct.values.map((acc) => acc.toRow()).toList()
      ..sort((a, b) {
        final byLoss = b.lossMinor.compareTo(a.lossMinor);
        return byLoss != 0 ? byLoss : a.productId.compareTo(b.productId);
      });
    return rows;
  }

  /// The profit reports need both ticks, exactly like the server: `reports`
  /// reaches the screen and `cost_profit` unlocks cost.
  ///
  /// Fails closed when no user is identified (P1): every UI call passes the
  /// signed-in user, so a null id can only mean a caller that skipped the
  /// gate, and it is refused as if it did not hold `cost_profit`. This is
  /// deliberately stricter than the older reporting methods, which still
  /// skip the check for an anonymous caller.
  Future<void> _requireProfitReports(String? userId) async {
    if (userId == null || userId.isEmpty) {
      throw Exception('This account does not have access to cost_profit.');
    }
    await requireFeature(_db, userId, feature: 'reports');
    await requireFeature(_db, userId, feature: 'cost_profit');
  }

  Future<DateTime?> _profitTrackingStartedAt() async {
    final rows = await _db.query(
      'settings',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [_trackingKey],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final value = rows.first['value'] as String?;
    if (value == null || value.isEmpty) return null;
    return DateTime.tryParse(value);
  }

  /// A period is cost-aware only when it reaches the moment tracking began.
  static bool _periodIsTracked(DateTime to, DateTime? trackingStartedAt) =>
      trackingStartedAt != null && to.isAfter(trackingStartedAt);

  static bool _dayIsTracked(DateTime day, DateTime? trackingStartedAt) {
    if (trackingStartedAt == null) return false;
    final dayEnd = DateTime(day.year, day.month, day.day + 1);
    return dayEnd.isAfter(trackingStartedAt);
  }

  /// Gross profit over the revenue it was computed from, in basis points.
  static int? _basisPoints(int profitMinor, int revenueMinor) {
    if (revenueMinor <= 0) return null;
    return CostMath.scaleByRatio(profitMinor, 10000, revenueMinor);
  }

  Future<List<_RevenueLine>> _revenueLines({
    required DateTime from,
    required DateTime to,
    String? productId,
    required DateTime? trackingStartedAt,
  }) async {
    final args = <Object?>[from.toIso8601String(), to.toIso8601String()];
    // The product filter is applied AFTER the per-sale discount split: a
    // line's share depends on its siblings' totals, so filtering the query
    // would give one product a different share than the whole sale did.
    final rows = await _db.rawQuery(
      '''
      SELECT s.id AS sale_id,
             s.customer_id AS customer_id,
             s.created_at AS created_at,
             s.discount_minor_units AS header_discount,
             si.id AS line_id,
             si.product_id AS product_id,
             si.product_name_snapshot AS product_name,
             si.billing_quantity_milliunits AS billing_qty,
             si.unit_factor_milliunits AS unit_factor,
             si.line_total_minor_units AS line_total,
             si.unit_cost_mm AS unit_cost_mm
      FROM sales s
      JOIN sale_items si ON si.sale_id = s.id
      WHERE s.status = 'COMPLETED'
        AND ${notDemoOperator('s.cashier_id')}
        AND s.created_at >= ? AND s.created_at < ?
      ORDER BY s.id ASC, si.id ASC
    ''',
      args,
    );

    // F1 (D-REPORT): a collect-later CANCEL reduces its sale line's revenue
    // by the refund actually credited and its cost by the cancelled quantity
    // at the line's frozen cost — on the SALE's day, because the reduction
    // rides inside the sale's own line rather than appearing on the cancel
    // date. A voided sale drops out above, and its CANCEL rows drop out with
    // it, so nothing is subtracted twice.
    final cancelRows = await _db.rawQuery(
      '''
      SELECT pk.sale_item_id AS line_id,
             SUM(pk.quantity_milliunits) AS cancel_qty,
             SUM(pk.refund_minor_units) AS refund_minor
      FROM sale_pickups pk
      JOIN sales s ON s.id = pk.sale_id
      WHERE pk.kind = 'CANCEL'
        AND s.status = 'COMPLETED'
        AND ${notDemoOperator('s.cashier_id')}
        AND s.created_at >= ? AND s.created_at < ?
      GROUP BY pk.sale_item_id
    ''',
      args,
    );
    final cancels = <String, ({int qtyMilli, int refundMinor})>{
      for (final row in cancelRows)
        row['line_id'] as String: (
          qtyMilli: (row['cancel_qty'] as num?)?.toInt() ?? 0,
          refundMinor: (row['refund_minor'] as num?)?.toInt() ?? 0,
        ),
    };

    // One sale's header discount is split across its own lines, so the shares
    // are computed per sale. Rows arrive ordered by sale then line id, which
    // is the tie-break order [DiscountAllocation] documents.
    final lines = <_RevenueLine>[];
    var index = 0;
    while (index < rows.length) {
      final saleId = rows[index]['sale_id'] as String;
      final group = <Map<String, Object?>>[];
      while (index < rows.length && rows[index]['sale_id'] == saleId) {
        group.add(rows[index]);
        index += 1;
      }
      final shares = DiscountAllocation.share(
        lineTotalsMinor: [
          for (final row in group)
            (row['line_total'] as num?)?.toInt() ?? 0,
        ],
        discountMinor: (group.first['header_discount'] as num?)?.toInt() ?? 0,
      );
      for (var i = 0; i < group.length; i += 1) {
        final row = group[i];
        if (productId != null && row['product_id'] != productId) continue;
        final occurredAt = DateTime.parse(row['created_at'] as String);
        final qtyMilli = CostMath.smallestQtyMilli(
          billingQtyMilli: (row['billing_qty'] as num?)?.toInt(),
          unitFactorMilli: (row['unit_factor'] as num?)?.toInt(),
        );
        final unitCostMm = (row['unit_cost_mm'] as num?)?.toInt();
        final cancel = cancels[row['line_id'] as String? ?? ''];
        final cancelQty = cancel?.qtyMilli ?? 0;
        final revenueMinor =
            ((row['line_total'] as num?)?.toInt() ?? 0) -
            shares[i] -
            (cancel?.refundMinor ?? 0);
        lines.add(
          _RevenueLine(
            giveaway: row['customer_id'] == 'giveaway',
            saleId: saleId,
            productId: row['product_id'] as String,
            productName: row['product_name'] as String? ?? '',
            occurredAt: occurredAt,
            qtyMilli: qtyMilli - cancelQty,
            revenueMinor: revenueMinor,
            costMinor: unitCostMm == null
                ? null
                : CostMath.valueMinor(qtyMilli, unitCostMm) -
                      CostMath.valueMinor(cancelQty, unitCostMm),
            tracked:
                trackingStartedAt != null &&
                !occurredAt.isBefore(trackingStartedAt),
          ),
        );
      }
    }
    // F2 bulk orders: a checked order's live lines are revenue on the day it
    // was checked, and the order counts as one sale. Workers' price never
    // enters revenue. The filter mirrors pos_report_sale_revenue_lines.
    final bulkRows = await _db.rawQuery(
      '''
      SELECT o.id AS order_id,
             o.checked_at AS checked_at,
             l.id AS line_id,
             l.product_id AS product_id,
             l.product_name_snapshot AS product_name,
             l.unit_factor_milliunits AS unit_factor,
             l.quantity_milliunits - l.cancelled_milliunits AS active_qty,
             l.unit_price_minor_units AS unit_price,
             l.unit_cost_mm AS unit_cost_mm
      FROM bulk_orders o
      JOIN bulk_order_lines l ON l.order_id = o.id
      WHERE o.checked_at IS NOT NULL
        AND l.deleted_at IS NULL
        AND l.quantity_milliunits > l.cancelled_milliunits
        AND o.checked_at >= ? AND o.checked_at < ?
        AND ${notDemoOperator('o.created_by')}
      ORDER BY o.id ASC, l.id ASC
    ''',
      args,
    );
    for (final row in bulkRows) {
      if (productId != null && row['product_id'] != productId) continue;
      final occurredAt = DateTime.parse(row['checked_at'] as String);
      final activeQty = (row['active_qty'] as num).toInt();
      final qtyMilli = CostMath.smallestQtyMilli(
        billingQtyMilli: activeQty,
        unitFactorMilli: (row['unit_factor'] as num?)?.toInt(),
      );
      final unitCostMm = (row['unit_cost_mm'] as num?)?.toInt();
      lines.add(
        _RevenueLine(
          saleId: row['order_id'] as String,
          productId: row['product_id'] as String,
          productName: row['product_name'] as String? ?? '',
          occurredAt: occurredAt,
          qtyMilli: qtyMilli,
          revenueMinor:
              (activeQty * (row['unit_price'] as num).toInt() + 500) ~/ 1000,
          costMinor: unitCostMm == null
              ? null
              : CostMath.valueMinor(qtyMilli, unitCostMm),
          tracked:
              trackingStartedAt != null &&
              !occurredAt.isBefore(trackingStartedAt),
        ),
      );
    }
    return lines;
  }

  /// Adjustment and stocktake write-offs in the period. A rejected movement
  /// never happened, a transfer moves stock between shops, and an operation
  /// carrying a `source_kind` belongs to the feature that posted it.
  Future<List<_LossMovement>> _stockLossMovements({
    required DateTime from,
    required DateTime to,
    String? productId,
  }) async {
    final rows = await _db.rawQuery(
      '''
      SELECT m.product_id AS product_id,
             COALESCE(p.name, m.product_id) AS product_name,
             m.quantity_milliunits AS quantity,
             m.unit_cost_mm AS unit_cost_mm,
             m.occurred_at AS occurred_at
      FROM stock_movements m
      JOIN stock_operations o ON o.id = m.operation_id
      LEFT JOIN products p ON p.id = m.product_id
      WHERE m.kind IN ('ADJUSTMENT_OUT', 'STOCKTAKE_OUT')
        AND m.status <> 'REJECTED'
        AND o.source_kind IS NULL
        AND m.occurred_at >= ? AND m.occurred_at < ?
        ${productId == null ? '' : 'AND m.product_id = ?'}
      ORDER BY m.occurred_at ASC, m.id ASC
    ''',
      [
        from.toIso8601String(),
        to.toIso8601String(),
        if (productId != null) productId,
      ],
    );
    return [
      for (final row in rows)
        _LossMovement(
          productId: row['product_id'] as String,
          productName: row['product_name'] as String? ?? '',
          occurredAt: DateTime.parse(row['occurred_at'] as String),
          qtyMilli: (row['quantity'] as num?)?.toInt() ?? 0,
          unitCostMm: (row['unit_cost_mm'] as num?)?.toInt(),
        ),
    ];
  }

  Future<int> _stockLossMinor({
    required DateTime from,
    required DateTime to,
    String? productId,
  }) async {
    final movements = await _stockLossMovements(
      from: from,
      to: to,
      productId: productId,
    );
    var total = 0;
    for (final movement in movements) {
      total += movement.valueMinor;
    }
    return total;
  }

  Future<Map<DateTime, int>> _stockLossByDay({
    required DateTime from,
    required DateTime to,
    String? productId,
  }) async {
    final movements = await _stockLossMovements(
      from: from,
      to: to,
      productId: productId,
    );
    final byDay = <DateTime, int>{};
    for (final movement in movements) {
      final day = DateTime(
        movement.occurredAt.year,
        movement.occurredAt.month,
        movement.occurredAt.day,
      );
      byDay[day] = (byDay[day] ?? 0) + movement.valueMinor;
    }
    return byDay;
  }

  static DailyProfit _dailyProfit({
    required DateTime day,
    required _ProfitTotals totals,
    required int stockLoss,
    required bool tracked,
  }) {
    return DailyProfit(
      day: day,
      revenueMinor: totals.revenueMinor,
      costMinor: tracked ? totals.costMinor : null,
      grossProfitMinor: tracked ? totals.grossProfitMinor : null,
      stockLossMinor: stockLoss,
      netProfitMinor: tracked ? totals.grossProfitMinor - stockLoss : null,
      marginBasisPoints: tracked
          ? _basisPoints(totals.grossProfitMinor, totals.costedRevenueMinor)
          : null,
      salesCount: totals.sales.length,
    );
  }

  static int _compareItems(ItemProfit a, ItemProfit b, ItemProfitSort sort) {
    switch (sort) {
      case ItemProfitSort.revenue:
        return b.revenueMinor.compareTo(a.revenueMinor);
      case ItemProfitSort.profit:
        final aProfit = a.profitMinor;
        final bProfit = b.profitMinor;
        if (aProfit == null && bProfit == null) return 0;
        if (aProfit == null) return 1;
        if (bProfit == null) return -1;
        return bProfit.compareTo(aProfit);
      case ItemProfitSort.quantity:
        return b.qtyMilliunits.compareTo(a.qtyMilliunits);
      case ItemProfitSort.name:
        return a.productName.toLowerCase().compareTo(
          b.productName.toLowerCase(),
        );
    }
  }

  @override
  Future<List<Map<String, dynamic>>> getCashierPerformance({
    String? userId,
    DateRange? period,
  }) async {
    await requireFeature(_db, userId, feature: 'reports');
    final rangeArgs = period == null
        ? <dynamic>[]
        : [period.start.toIso8601String(), period.end.toIso8601String()];
    final rangeClause = period == null
        ? ''
        : ' AND sales.created_at >= ? AND sales.created_at < ?';
    return _db.rawQuery('''
      SELECT users.username, COUNT(sales.id) AS total_sales, COALESCE(SUM(sales.total_minor_units - COALESCE((SELECT SUM(pk.refund_minor_units)
        FROM sale_pickups pk WHERE pk.sale_id = sales.id AND pk.kind = 'CANCEL'), 0)), 0) AS total_revenue
      FROM sales
      JOIN users ON sales.cashier_id = users.id
      WHERE sales.status = 'COMPLETED'
        AND ${notDemoOperator('sales.cashier_id')}
        AND sales.payment_method IN ('CASH', 'BANK', 'MIXED')$rangeClause
      GROUP BY users.id, users.username
      ORDER BY total_revenue DESC
    ''', rangeArgs);
  }
}

/// One completed sale line, ready for the profit reports.
class _RevenueLine {
  _RevenueLine({
    this.giveaway = false,
    required this.saleId,
    required this.productId,
    required this.productName,
    required this.occurredAt,
    required this.qtyMilli,
    required this.revenueMinor,
    required this.costMinor,
    required this.tracked,
  });

  final bool giveaway;

  final String saleId;
  final String productId;
  final String productName;
  final DateTime occurredAt;
  final int qtyMilli;

  /// Line total minus this line's share of the header discount, minus the
  /// collect-later CANCEL refunds credited against the line (F1 D-REPORT).
  final int revenueMinor;

  /// Cost at the line's `unit_cost_mm` snapshot, or null when unknown.
  final int? costMinor;

  /// False for a line sold before profit tracking began.
  final bool tracked;

  DateTime get day => DateTime(occurredAt.year, occurredAt.month, occurredAt.day);
}

/// One adjustment or stocktake write-off.
class _LossMovement {
  _LossMovement({
    required this.productId,
    required this.productName,
    required this.occurredAt,
    required this.qtyMilli,
    required this.unitCostMm,
  });

  final String productId;
  final String productName;
  final DateTime occurredAt;
  final int qtyMilli;
  final int? unitCostMm;

  int get valueMinor =>
      unitCostMm == null ? 0 : CostMath.valueMinor(qtyMilli, unitCostMm!);
}

/// Running totals over a set of revenue lines.
class _ProfitTotals {
  int revenueMinor = 0;
  int costMinor = 0;
  int grossProfitMinor = 0;

  /// Revenue of the lines profit was computed over — the margin basis.
  int costedRevenueMinor = 0;
  int missingCostLines = 0;
  final Set<String> sales = <String>{};

  void addAll(List<_RevenueLine> lines) {
    for (final line in lines) {
      add(line);
    }
  }

  void add(_RevenueLine line) {
    revenueMinor += line.revenueMinor;
    sales.add(line.saleId);
    if (!line.tracked) return;
    final cost = line.costMinor;
    if (cost == null) {
      missingCostLines += 1;
      return;
    }
    costMinor += cost;
    grossProfitMinor += line.revenueMinor - cost;
    costedRevenueMinor += line.revenueMinor;
  }
}

/// One product's running totals across a set of revenue lines.
class _ItemAccumulator {
  _ItemAccumulator(this.productId);

  final String productId;
  String productName = '';
  int qtyMilli = 0;
  int revenueMinor = 0;
  int costMinor = 0;
  int grossProfitMinor = 0;
  int costedRevenueMinor = 0;
  bool hasCost = false;

  void add(_RevenueLine line) {
    if (productName.isEmpty) productName = line.productName;
    qtyMilli += line.qtyMilli;
    revenueMinor += line.revenueMinor;
    if (!line.tracked) return;
    final cost = line.costMinor;
    if (cost == null) return;
    hasCost = true;
    costMinor += cost;
    grossProfitMinor += line.revenueMinor - cost;
    costedRevenueMinor += line.revenueMinor;
  }

  ItemProfit toItemProfit() => ItemProfit(
    productId: productId,
    productName: productName,
    qtyMilliunits: qtyMilli,
    revenueMinor: revenueMinor,
    costMinor: hasCost ? costMinor : null,
    profitMinor: hasCost ? grossProfitMinor : null,
    marginBasisPoints: hasCost && costedRevenueMinor > 0
        ? CostMath.scaleByRatio(grossProfitMinor, 10000, costedRevenueMinor)
        : null,
  );
}

/// One product's accumulated write-offs.
class _LossAccumulator {
  _LossAccumulator(this.productId, [this.productName = '']);

  final String productId;
  final String productName;
  int qtyMilli = 0;
  int lossMinor = 0;
  int movementCount = 0;

  void add(_LossMovement movement) {
    qtyMilli += movement.qtyMilli;
    lossMinor += movement.valueMinor;
    movementCount += 1;
  }

  StockLossRow toRow() => StockLossRow(
    productId: productId,
    productName: productName,
    qtyMilliunits: qtyMilli,
    lossMinor: lossMinor,
    movementCount: movementCount,
  );
}
