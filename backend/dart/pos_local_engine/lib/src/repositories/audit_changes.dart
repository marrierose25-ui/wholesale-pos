import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';

import '../sync/sync_outbox.dart';

/// Who changed prices, items and customers. Audit rows are not synced: this
/// device writes its own and the server writes its own when the change arrives
/// (pos_log_product / pos_log_customer, which say the same words).
class AuditChanges {
  AuditChanges._();

  /// An import from a file writes one row for the lot (see [imported]).
  static bool importing = false;

  static String _money(Object? minor) {
    if (minor == null) return 'none';
    final text = MoneyUtils.formatBr((minor as num).toInt()).split(' ').first;
    return text.contains('.') ? text : '$text.00';
  }

  static String _text(Object? value) =>
      '${value ?? ''}'.trim().isEmpty ? 'none' : '$value'.trim();

  static Future<void> _write(
    DatabaseExecutor db,
    String action,
    String details, [
    String? userId,
  ]) async {
    final actor = userId ?? SyncOutbox.signedInUserId;
    if (actor == null || importing) return;
    await db.insert('audit_logs', {
      'id': const Uuid().v4(),
      'user_id': actor,
      'action': action,
      'details': details,
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  /// [before] is null for a new item. Both are `products` rows.
  static Future<void> product(
    DatabaseExecutor db,
    Map<String, Object?>? before,
    Map<String, Object?> after, {
    String? userId,
  }) async {
    final name = after['name'];
    bool live(Map<String, Object?> row) =>
        row['is_active'] != 0 && row['deleted_at'] == null;
    final bought = (after['bought_price_minor_units'] as num?)?.toInt() ?? 0;
    final was = (before?['bought_price_minor_units'] as num?)?.toInt() ?? 0;
    if (before == null) {
      await _write(
        db,
        'PRODUCT_CREATED',
        '$name: added, selling price '
            '${_money(after['selling_price_minor_units'])} Br',
        userId,
      );
    } else {
      final changes = [
        for (final (column, label) in const [
          ('name', 'name'),
          ('code', 'code'),
        ])
          if (before[column] != after[column])
            '$label ${_text(before[column])} to ${_text(after[column])}',
        for (final (column, label) in const [
          ('selling_price_minor_units', 'selling price'),
          ('discount_price_minor_units', 'discount'),
          ('workers_price_minor_units', "workers' price"),
        ])
          if (before[column] != after[column])
            '$label ${_money(before[column])} to ${_money(after[column])} Br',
      ];
      if (changes.isNotEmpty) {
        await _write(
          db,
          'PRODUCT_UPDATED',
          '$name: ${changes.join(', ')}',
          userId,
        );
      }
      if (live(before) != live(after)) {
        await _write(
          db,
          live(after) ? 'PRODUCT_RESTORED' : 'PRODUCT_DELETED',
          '$name: ${live(after) ? 'brought back' : 'removed'}',
          userId,
        );
      }
    }
    if (bought != was) {
      await _write(
        db,
        'PRODUCT_COST_CHANGED',
        '$name: bought price ${_money(was)} to ${_money(bought)} Br',
        userId,
      );
    }
  }

  /// [before] is null for a new customer. Both are `pos_customers` rows.
  static Future<void> customer(
    DatabaseExecutor db,
    Map<String, Object?>? before,
    Map<String, Object?> after, {
    String? userId,
  }) async {
    final name = after['name'];
    if (before == null) {
      await _write(db, 'CUSTOMER_CREATED', '$name: added', userId);
    } else if (before['deleted_at'] == null && after['deleted_at'] != null) {
      await _write(db, 'CUSTOMER_DELETED', '$name: removed', userId);
    } else {
      final changes = [
        for (final column in const ['name', 'phone', 'notes'])
          if (_text(before[column]) != _text(after[column]))
            '$column ${_text(before[column])} to ${_text(after[column])}',
      ];
      if (changes.isEmpty) return;
      await _write(
        db,
        'CUSTOMER_UPDATED',
        '$name: ${changes.join(', ')}',
        userId,
      );
    }
  }

  static Future<void> imported(
    DatabaseExecutor db, {
    required int items,
    required int customers,
    required String userId,
  }) => _write(
    db,
    'IMPORT_DONE',
    'Added $items ${items == 1 ? 'item' : 'items'} and $customers '
        '${customers == 1 ? 'customer' : 'customers'} from a file.',
    userId,
  );
}
