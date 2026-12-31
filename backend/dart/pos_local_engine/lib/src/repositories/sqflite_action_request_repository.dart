import 'dart:convert';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/users.dart';
import 'package:sqflite_common/sqlite_api.dart';
import 'package:uuid/uuid.dart';

import '../sync/sync_outbox.dart';
import 'feature_gate.dart';

class SqfliteActionRequestRepository implements ActionRequestRepository {
  final Database _db;

  /// Sends the answer to the server. Null on a build without one.
  final Future<void> Function(Map<String, Object?> body, String userId)?
  answer;

  SqfliteActionRequestRepository(this._db, {this.answer});

  @override
  Future<void> ask({
    required String action,
    required String targetId,
    required Map<String, Object?> wanted,
    required String line,
    required String userId,
  }) async {
    final type = kRequestTargets[action]!;
    await _db.transaction((txn) async {
      final user = (await rightsUser(txn, userId))!;
      if (may(user, action) == Right.no) {
        throw Exception('You may not do this.');
      }
      final open = await txn.query(
        'action_requests',
        columns: const ['id'],
        where: "action = ? AND target_id = ? AND status IN ('PENDING','APPROVING')",
        whereArgs: [action, targetId],
        limit: 1,
      );
      if (open.isNotEmpty) {
        throw Exception(
          'There is a request for this already. Wait for the answer or take it back.',
        );
      }
      final id = const Uuid().v4();
      final row = <String, Object?>{
        'id': id,
        'action': action,
        'target_type': type,
        'target_id': targetId,
        'wanted': jsonEncode(wanted),
        'line': line,
        'asked_by': userId,
        'asked_at': DateTime.now().toIso8601String(),
        'status': 'PENDING',
      };
      await txn.insert('action_requests', row);
      await _queue(txn, row);
    });
  }

  Future<void> _queue(Transaction txn, Map<String, Object?> row) =>
      SyncOutbox.upsertRow(
        txn,
        entityType: SyncEntities.actionRequest,
        entityId: row['id'] as String,
        row: {...row, 'wanted': jsonDecode(row['wanted'] as String? ?? '{}')},
      );

  @override
  Future<List<ActionRequest>> list(String userId) async {
    final user = (await rightsUser(_db, userId))!;
    final answers = may(user, 'approve_requests') == Right.yes;
    final rows = await _db.rawQuery(
      'SELECT r.*, a.username AS asked_by_name, d.username AS decided_by_name '
      'FROM action_requests r LEFT JOIN users a ON a.id = r.asked_by '
      'LEFT JOIN users d ON d.id = r.decided_by WHERE r.asked_by = ? '
      "${answers ? "OR r.status IN ('PENDING','APPROVING') " : ''}"
      'ORDER BY r.asked_at DESC LIMIT 200',
      [userId],
    );
    // Only what this person may answer, and their own.
    return [
      for (final r in rows.map(ActionRequest.fromRow))
        if (r.askedBy == userId || may(user, r.action) == Right.yes) r,
    ];
  }

  @override
  Future<void> takeBack(String id, String userId) async {
    await _db.transaction((txn) async {
      final rows = await txn.query(
        'action_requests',
        where: "id = ? AND asked_by = ? AND status = 'PENDING'",
        whereArgs: [id, userId],
      );
      if (rows.isEmpty) throw Exception('This request was answered already.');
      await txn.update(
        'action_requests',
        {'status': 'TAKEN_BACK'},
        where: 'id = ?',
        whereArgs: [id],
      );
      await _queue(txn, {...rows.first, 'status': 'TAKEN_BACK'});
    });
  }

  @override
  Future<void> decide(
    String id, {
    required bool yes,
    String? note,
    required String userId,
  }) async {
    if (answer == null) {
      throw Exception('Answering needs internet. Try again when you are online.');
    }
    await answer!({'id': id, 'yes': yes, 'note': ?note}, userId);
  }
}
