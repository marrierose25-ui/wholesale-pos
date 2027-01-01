import 'workers_pay_entry.dart';

/// Two payouts that may have paid the same balance on separate devices.
typedef WorkersDoublePayment = ({WorkersPayEntry first, WorkersPayEntry second});

WorkersDoublePayment? possibleWorkersDoublePayment(List<WorkersPayEntry> entries) {
  final voided = {
    for (final e in entries)
      if (e.kind == 'PAYOUT_VOID' && e.sourceId != null) e.sourceId,
  };
  final ordered = [...entries]..sort((a, b) {
    final time = a.createdAt.compareTo(b.createdAt);
    return time != 0 ? time : a.id.compareTo(b.id);
  });
  var balance = 0;
  WorkersPayEntry? previous;
  WorkersDoublePayment? pair;
  for (final e in ordered) {
    if (e.kind == 'PAYOUT_VOID' || (e.kind == 'PAYOUT' && voided.contains(e.sourceId))) continue;
    if (e.kind == 'PAYOUT') {
      final amount = -e.amountMinorUnits;
      if (previous != null && balance - amount < 0 &&
          balance - previous.amountMinorUnits >= amount) {
        pair = (first: previous, second: e);
      }
      previous = e;
    }
    balance += e.amountMinorUnits;
  }
  return balance < 0 ? pair : null;
}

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

/// What one payment was for: everything earned since the payment before it.
/// [before] is what that payment had left unpaid.
typedef WorkersPayPayment = ({List<WorkersPayEntry> earned, int before, int paid});

/// Raw entries, newest first. Voided payments count as never made. Null when
/// the payment is not in the ledger.
WorkersPayPayment? workersPayPayment(
  List<WorkersPayEntry> entries,
  String movementId,
) {
  final at = entries.indexWhere((e) => e.id == 'wp:pay:$movementId');
  if (at < 0) return null;
  final voided = {
    for (final e in entries)
      if (e.kind == 'PAYOUT_VOID') e.sourceId,
  };
  final earned = <WorkersPayEntry>[];
  var before = 0;
  var reachedPayment = false;
  for (final e in entries.skip(at + 1)) {
    if (e.kind == 'PAYOUT_VOID') continue;
    if (e.kind == 'PAYOUT') {
      if (voided.contains(e.sourceId)) continue;
      reachedPayment = true;
    }
    if (reachedPayment) {
      before += e.amountMinorUnits;
    } else {
      earned.add(e);
    }
  }
  return (earned: earned, before: before, paid: -entries[at].amountMinorUnits);
}

/// Builds display rows from the sources of the entries in the requested period.
/// [takes] holds the faktur lines too; those carry `cancelled_milliunits`.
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
  // How much of a faktur line an amount is for; null when it is not certain.
  int? lineQty(Map<String, dynamic> line, int value) {
    final qty = number(line['quantity_milliunits']);
    final rate = number(line['workers_price_minor_units']);
    for (final q in [
      qty,
      qty - number(line['cancelled_milliunits']),
      if (rate > 0 && value * 1000 % rate == 0) value * 1000 ~/ rate,
    ]) {
      if (amount(rate, q) == value) return q;
    }
    return null;
  }
  final result = <WorkersPayEntry>[];
  for (final e in entries) {
    // A device's faktur row that the cloud did not count.
    if (e.amountMinorUnits == 0 && e.kind.startsWith('BULK_')) continue;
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
        quantity: take.containsKey('cancelled_milliunits')
            ? lineQty(take, e.amountMinorUnits.abs())
            : number(take['quantity_milliunits']),
        unit: take['unit_label'] as String?,
        rate: number(take['workers_price_minor_units']),
        customerId: take['buyer_id'] as String?,
        customerName: take['buyer_name'] as String?,
        description: "${take['order_no'] == null ? 'Faktur' : 'F-${take['order_no'].toString().padLeft(5, '0')}'}${e.kind != 'BULK_RETURN' ? '' : take.containsKey('cancelled_milliunits') ? ' refund' : ' return'}"));
    } else {
      result.add(e.displayRow(suffix: 'entry', amount: e.amountMinorUnits,
        description: e.kind.startsWith('PAYOUT') ? 'Paid'
            : e.id.startsWith('wp:pvoid:') ? 'Purchase void ${_purchaseRef(e.sourceId!)}'
            : e.kind.startsWith('BULK_') ? 'Faktur'
            : e.kind == 'PURCHASE_EDIT' ? 'Purchase edit' : 'Purchase'));
    }
  }
  return result;
}

int workersPayTotal(List<WorkersPayEntry> entries) =>
    entries.fold(0, (sum, e) => sum + e.amountMinorUnits);

typedef WorkersPayPerson = ({String name, int total, List<WorkersPayEntry> entries});

/// Faktur rows per customer, by id: two customers can share a name.
List<WorkersPayPerson> workersPayByPerson(List<WorkersPayEntry> fakturs) {
  final people = <String?, List<WorkersPayEntry>>{};
  for (final e in fakturs) {
    (people[e.customerId] ??= []).add(e);
  }
  return [
    for (final entries in people.values)
      (
        name: entries.first.customerName ?? 'No name',
        total: workersPayTotal(entries),
        entries: entries,
      ),
  ];
}

String _purchaseRef(String id) =>
    'DP-${(id.length <= 8 ? id : id.substring(0, 8)).toUpperCase()}';
