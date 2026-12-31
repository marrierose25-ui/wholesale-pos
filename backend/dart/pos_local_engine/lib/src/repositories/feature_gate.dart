import 'package:sqflite/sqflite.dart';

import 'package:pos_core/catalog.dart';
import 'package:pos_core/users.dart';

/// The person, or null when nobody is named (tests that predate the gate).
Future<User?> rightsUser(DatabaseExecutor executor, String? userId) async {
  if (userId == null) return null;
  final rows = await executor.query(
    'users',
    where: 'id = ? AND deleted_at IS NULL',
    whereArgs: [userId],
    limit: 1,
  );
  if (rows.isEmpty) throw Exception('User not found.');
  return User.fromMap(rows.first);
}

/// Passes on Yes, and on Ask where asking is what the caller does.
Future<void> requireAction(
  DatabaseExecutor executor,
  String? userId,
  String action, {
  bool askIsEnough = false,
}) async {
  final user = await rightsUser(executor, userId);
  if (user == null) return;
  final right = may(user, action);
  if (right == Right.yes || (askIsEnough && right == Right.ask)) return;
  throw Exception(
    right == Right.ask
        ? 'This needs a yes. Use "Ask".'
        : 'You may not do this: ${kRightRulesByKey[action]!.label}.',
  );
}

Future<void> requireActions(
  DatabaseExecutor executor,
  String? userId,
  Iterable<String> actions,
) async {
  for (final action in actions) {
    await requireAction(executor, userId, action);
  }
}

/// Saying yes to a request of [action]: both rights, and not to your own.
Future<void> requireDecision(
  DatabaseExecutor executor,
  String userId,
  String action, {
  String? requestedBy,
}) async {
  await requireActions(executor, userId, ['approve_requests', action]);
  if (requestedBy == userId &&
      (await rightsUser(executor, userId))?.role != 'OWNER') {
    throw Exception('Someone else has to say yes to your own request.');
  }
}

/// The item's own price for the unit that holds [factor] smallest units.
Future<int?> itemUnitPrice(
  DatabaseExecutor executor,
  String productId,
  int factor,
) async {
  final rows = await executor.query(
    'products',
    where: 'id = ?',
    whereArgs: [productId],
    limit: 1,
  );
  if (rows.isEmpty) return null;
  final product = Product.fromMap(rows.first);
  for (var i = 0; i < product.unitOptionCount; i++) {
    if (product.unitFactorMilliunitsAt(i) == factor) {
      return product.priceForUnitIndex(i);
    }
  }
  return null;
}

/// Only an active owner passes.
Future<void> requireOwner(DatabaseExecutor executor, String userId) async {
  final rows = await executor.query(
    'users',
    columns: ['id'],
    where: "id = ? AND role = 'OWNER' AND is_active = 1 AND deleted_at IS NULL",
    whereArgs: [userId],
    limit: 1,
  );
  if (rows.isEmpty) throw Exception('Only the owner can do this.');
}

/// Owner always passes; staff must hold [feature] (or one of [aliases]).
///
/// Shared by the operational repositories and the reporting repository so the
/// permission gate has exactly one implementation per storage engine.
Future<void> requireFeature(
  DatabaseExecutor executor,
  String? userId, {
  required String feature,
  List<String> aliases = const [],
}) async {
  // No user identified (e.g. tests that predate this gate): skip the check.
  if (userId == null || userId.isEmpty) return;
  final rows = await executor.query(
    'users',
    columns: ['role', 'permissions'],
    where: 'id = ? AND deleted_at IS NULL',
    whereArgs: [userId],
    limit: 1,
  );
  if (rows.isEmpty) {
    throw Exception('User not found.');
  }
  if (rows.first['role'] == 'OWNER') return;
  final held = User.decodePermissions(rows.first['permissions']);
  final required = <String>{feature, ...aliases};
  if (!held.any(required.contains)) {
    throw Exception('This account does not have access to $feature.');
  }
}
