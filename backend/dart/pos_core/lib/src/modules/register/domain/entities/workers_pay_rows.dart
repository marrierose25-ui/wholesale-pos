import 'workers_pay_entry.dart';

/// Entries are newest first. Stop at the last zero balance, before expanding
/// purchases into display rows.
List<WorkersPayEntry> workersPayWindow(List<WorkersPayEntry> entries, int balance) {
  var sum = 0;
  final window = <WorkersPayEntry>[];
  for (final entry in entries) {
    window.add(entry);
    sum += entry.amountMinorUnits;
    if (sum == balance) break;
  }
  return window;
}

/// Builds display rows from the sources of the entries in the requested period.
List<WorkersPayEntry> workersPayRows(
  List<WorkersPayEntry> entries, {
  required List<Map<String, dynamic>> purchaseLines,
  required List<Map<String, dynamic>> revisions,
  required List<Map<String, dynamic>> takes,
}) {
  final revisionPurchase = {
    for (final r in revisions) r['id'] as String: r['purchase_id'] as String,
  };
  String? purchaseOf(WorkersPayEntry e) => switch (e.kind) {
    'PURCHASE' => e.sourceId,
    'PURCHASE_EDIT' => revisionPurchase[e.sourceId],
    _ => null,
  };
  final totals = <String, int>{};
  final purchaseEntries = <String, WorkersPayEntry>{};
  final latestEdits = <String, WorkersPayEntry>{};
  for (final e in entries) {
    final id = purchaseOf(e);
    if (id != null) {
      totals[id] = (totals[id] ?? 0) + e.amountMinorUnits;
      if (e.kind == 'PURCHASE') purchaseEntries[id] = e;
      if (e.kind == 'PURCHASE_EDIT') latestEdits.putIfAbsent(id, () => e);
    }
  }
  final seen = <String>{};
  final takeById = {for (final t in takes) t['id'] as String: t};
  int number(Object? v) => (v as num?)?.toInt() ?? 0;
  int amount(int rate, int qty) => (rate * qty + 500) ~/ 1000;
  final result = <WorkersPayEntry>[];
  for (final e in entries) {
    final purchase = purchaseOf(e);
    if (purchase != null) {
      if (!purchaseEntries.containsKey(purchase)) {
        result.add(e.displayRow(suffix: 'edit', amount: e.amountMinorUnits,
          description: 'Purchase edit'));
        continue;
      }
      if (!seen.add(purchase)) continue;
      final original = purchaseEntries[purchase]!;
      var sum = 0;
      for (final line in purchaseLines.where((l) => l['purchase_id'] == purchase)) {
        final qty = number(line['quantity_milliunits']);
        final rate = number(line['workers_price_minor_units']);
        final value = amount(rate, qty);
        if (value == 0) continue;
        sum += value;
        result.add(original.displayRow(suffix: line['id'] as String, amount: value,
          item: line['product_name'] as String?, quantity: qty,
          unit: line['unit'] as String?, rate: rate, description: _purchaseRef(purchase)));
      }
      final difference = totals[purchase]! - sum;
      if (difference != 0) {
        result.add((latestEdits[purchase] ?? original).displayRow(suffix: 'edit', amount: difference, description: 'Purchase edit'));
      }
      continue;
    }
    final take = takeById[e.sourceId];
    if ((e.kind == 'BULK_LOAD' || e.kind == 'BULK_RETURN') && take != null) {
      result.add(e.displayRow(suffix: 'take', amount: e.amountMinorUnits,
        item: take['product_name_snapshot'] as String?,
        quantity: number(take['quantity_milliunits']),
        unit: take['unit_label'] as String?,
        rate: number(take['workers_price_minor_units']),
        description: "${take['order_no'] == null ? 'Faktur' : 'F-${take['order_no'].toString().padLeft(5, '0')}'}${e.kind == 'BULK_RETURN' ? ' return' : ''}"));
    } else {
      result.add(e.displayRow(suffix: 'entry', amount: e.amountMinorUnits,
        description: e.kind.startsWith('PAYOUT') ? 'Paid'
            : e.id.startsWith('wp:pvoid:') ? 'Purchase void ${_purchaseRef(e.sourceId!)}'
            : e.kind == 'PURCHASE_EDIT' ? 'Purchase edit' : 'Purchase'));
    }
  }
  return result;
}

String _purchaseRef(String id) =>
    'DP-${(id.length <= 8 ? id : id.substring(0, 8)).toUpperCase()}';
