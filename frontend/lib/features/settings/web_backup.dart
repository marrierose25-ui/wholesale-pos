import 'dart:convert';

import 'package:pos_cloud_engine/pos_cloud_engine.dart' show CloudApiClient;
import 'package:pos_contracts/pos_contracts.dart' show kSyncTableOrder;

/// Reads the whole shop from the server as one backup file. A phone or PC can
/// bring it back.
class WebBackup {
  WebBackup(this._api, {this.pause = const Duration(seconds: 2)});

  final CloudApiClient _api;

  /// Between two passes, so that a busy shop gets a quiet moment.
  final Duration pause;

  static const _tables = [...kSyncTableOrder, 'salesman_item_costs'];

  /// The tables without an `id`.
  static const _keys = {
    'product_images': ['product_id', 'image_id'],
    'stocktake_lines': ['operation_id', 'product_id'],
  };
  static const _maxPasses = 30;
  static const _auditPage = 1000;

  final _cursors = <String, Object?>{};
  final _rows = {
    for (final table in _tables) table: <String, Map<String, dynamic>>{},
  };

  /// The file in parts: a shop of three years is too long for one text.
  Future<List<String>> read({void Function(int rows)? onProgress}) async {
    // People go on selling meanwhile. A pass over all tables that brings
    // nothing new proves that what we hold belongs together.
    for (var pass = 1; await _pass(onProgress); pass++) {
      if (pass == _maxPasses) {
        throw Exception(
          'The shop is too busy to make a backup now. Try again in a minute.',
        );
      }
      await Future<void>.delayed(pause);
    }
    final audit = await _auditLogs();
    await _api.call('backup_done');
    return [
      '{"kind":"cloud","format":1,'
          '"exported_at":"${DateTime.now().toUtc().toIso8601String()}",'
          '"tables":{',
      for (final (i, table) in _tables.indexed) ...[
        '${i == 0 ? '' : ','}"$table":[',
        ..._list(_rows[table]!.values),
        ']',
      ],
      '},"audit_logs":[',
      ..._list(audit),
      ']}',
    ];
  }

  static Iterable<String> _list(Iterable<Map<String, dynamic>> rows) sync* {
    var comma = '';
    for (final row in rows) {
      yield '$comma${jsonEncode(row)}';
      comma = ',';
    }
  }

  /// Every table once, from where it was. Whether a row was new or different.
  Future<bool> _pass(void Function(int rows)? onProgress) async {
    var changed = false;
    var asked = _tables;
    while (asked.isNotEmpty) {
      final answer = await _api.call('backup_pull', {
        'pages': [
          for (final table in asked) {'table': table, 'cursor': _cursors[table]},
        ],
      });
      final pages = (answer['pages'] as List).cast<Map<String, dynamic>>();
      for (final page in pages) {
        final table = page['table'] as String;
        for (final row in (page['rows'] as List).cast<Map<String, dynamic>>()) {
          changed |= _keep(table, row);
        }
        // Null while the last rows are only seconds old: they come again.
        _cursors[table] = page['next_cursor'] ?? _cursors[table];
      }
      onProgress?.call(_rows.values.fold(0, (sum, rows) => sum + rows.length));
      final next = pages.isNotEmpty && pages.last['has_more'] == true
          ? pages.last['table']
          : answer['next'];
      asked = next == null ? const [] : _tables.sublist(_tables.indexOf('$next'));
    }
    return changed;
  }

  /// A changed row goes to the end, where the server has it too.
  bool _keep(String table, Map<String, dynamic> row) {
    final rows = _rows[table]!;
    final key = jsonEncode([
      for (final column in _keys[table] ?? const ['id']) row[column],
    ]);
    final old = rows[key];
    if (old != null && jsonEncode(old) == jsonEncode(row)) return false;
    rows.remove(key);
    rows[key] = row;
    return true;
  }

  Future<List<Map<String, dynamic>>> _auditLogs() async {
    final all = <Map<String, dynamic>>[];
    while (true) {
      final answer = await _api.call('backup_audit_logs', {
        if (all.isNotEmpty)
          'after': {'created_at': all.last['created_at'], 'id': all.last['id']},
      });
      final rows = (answer['rows'] as List).cast<Map<String, dynamic>>();
      all.addAll(rows);
      if (rows.length < _auditPage) return all;
    }
  }
}
