import 'dart:convert';
import 'dart:js_interop';

import 'package:pos_cloud_engine/pos_cloud_engine.dart' show CloudApiClient;
import 'package:pos_contracts/pos_contracts.dart' show kSyncTableOrder;
import 'package:web/web.dart' as web;

/// Saves a backup of the shop from the browser as a JSON file.
class WebBackup {
  final CloudApiClient api;
  WebBackup(this.api);

  static const int _maxPasses = 30;

  Future<void> run({void Function(String)? onProgress}) async {
    // tables = kSyncTableOrder (includes salesman_item_costs)
    final tables = List<String>.from(kSyncTableOrder);
    // cursors per table
    final cursors = <String, Map<String, dynamic>?>{};
    for (final t in tables) { cursors[t] = null; }
    // held rows per table keyed by row key
    final held = <String, Map<String, Map<String, dynamic>>>{};
    for (final t in tables) { held[t] = {}; }

    String rowKey(String table, Map<String, dynamic> row) {
      // id or composite keys
      if (row.containsKey('id')) return row['id'].toString();
      if (table == 'product_images') {
        return '${row['product_id']}|${row['image_id']}';
      }
      if (table == 'stocktake_lines') {
        return '${row['operation_id']}|${row['product_id']}';
      }
      return row.toString();
    }

    int totalRows() => held.values.fold(0, (a, b) => a + b.length);

    // Pass 1 + subsequent passes
    var pass = 0;
    while (pass < _maxPasses) {
      pass++;
      var anyNewOrDifferent = false;
      final pages = <Map<String, dynamic>>[];
      for (final t in tables) {
        pages.add({'table': t, 'cursor': cursors[t]});
      }
      final res = await api.call('backup_pull', {
        'pages': pages,
        'limit': 1000,
      });
      final returned = (res['pages'] as List? ?? const []);
      // build map table->page
      final byTable = <String, Map<String, dynamic>>{};
      for (final p in returned) {
        byTable[p['table'] as String] = Map<String, dynamic>.from(p as Map);
      }
      for (final t in tables) {
        final page = byTable[t];
        final rows = (page?['rows'] as List? ?? const []);
        final nextCursor = page?['next_cursor'];
        if (nextCursor != null) {
          cursors[t] = Map<String, dynamic>.from(nextCursor as Map);
        } else {
          // keep cursor
        }
        for (final r in rows) {
          final row = Map<String, dynamic>.from(r as Map);
          final key = rowKey(t, row);
          final existing = held[t]![key];
          if (existing == null || !_deepEquals(existing, row)) {
            anyNewOrDifferent = true;
          }
          held[t]![key] = row;
        }
      }
      onProgress?.call('Reading\u2026 ${totalRows()} rows');
      // check if all cursors at end: a pass with no has_more for all tables
      final allDone = byTable.values.every((p) => p['has_more'] != true);
      // We need at least one pass with no new/different AND all cursors at end
      if (allDone && !anyNewOrDifferent && pass > 1) {
        break;
      }
      if (allDone && !anyNewOrDifferent) {
        // first pass already stable? still break if no changes on first pass only if pass>=1; but spec: more passes until stable
        if (pass >= 2) break;
      }
      // delay 2s between passes (skip after last)
      if (pass < _maxPasses) {
        await Future.delayed(const Duration(seconds: 2));
      }
    }

    // audit logs
    final auditLogs = <Map<String, dynamic>>[];
    Map<String, dynamic>? after;
    while (true) {
      final res = await api.call('backup_audit_logs', {'after': after});
      final rows = (res['rows'] as List? ?? const []);
      if (rows.isEmpty) break;
      for (final r in rows) {
        auditLogs.add(Map<String, dynamic>.from(r as Map));
      }
      final last = auditLogs.last;
      after = {'created_at': last['created_at'], 'id': last['id']};
      if (rows.isEmpty) break;
    }

    await api.call('backup_done', const {});

    // build JSON as list of text parts
    final parts = <String>[];
    parts.add('{"kind":"cloud","format":1,"exported_at":"${DateTime.now().toIso8601String()}","tables":{');
    var firstTable = true;
    for (final t in tables) {
      if (!firstTable) parts.add(',');
      firstTable = false;
      parts.add('"$t":[');
      final rows = held[t]!.values.toList();
      // order: by received_at then key, stock_movements by cloud_seq
      rows.sort((a, b) {
        if (t == 'stock_movements') {
          final sa = (a['cloud_seq'] ?? 0) as num;
          final sb = (b['cloud_seq'] ?? 0) as num;
          return sa.compareTo(sb);
        }
        final ra = a['received_at']?.toString() ?? '';
        final rb = b['received_at']?.toString() ?? '';
        if (ra != rb) return ra.compareTo(rb);
        return rowKey(t, a).compareTo(rowKey(t, b));
      });
      for (var i = 0; i < rows.length; i++) {
        if (i > 0) parts.add(',');
        parts.add(jsonEncode(rows[i]));
      }
      parts.add(']');
    }
    parts.add('},"audit_logs":[');
    for (var i = 0; i < auditLogs.length; i++) {
      if (i > 0) parts.add(',');
      parts.add(jsonEncode(auditLogs[i]));
    }
    parts.add(']}');

    final blob = web.Blob(parts.map((p) => p.toJS).toList().toJS);
    final url = web.URL.createObjectURL(blob);
    final a = web.document.createElement('a') as web.HTMLAnchorElement;
    a.href = url;
    final now = DateTime.now().toIso8601String().replaceAll(':', '-').substring(0, 19);
    a.download = 'wholesale_pos_backup_$now.json';
    a.click();
    web.URL.revokeObjectURL(url);
  }

  bool _deepEquals(Object? a, Object? b) {
    return jsonEncode(a) == jsonEncode(b);
  }
}
