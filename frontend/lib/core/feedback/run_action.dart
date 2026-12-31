import 'package:material_ui/material_ui.dart';

import 'friendly_error.dart';
import 'result_overlay.dart';

/// Runs [action], then shows the shared ✓ or ✗ result card. Returns the
/// action's value on success, or null when it threw (the plain reason is
/// already on screen).
Future<T?> runAction<T>(
  BuildContext context, {
  required Future<T> Function() action,
  required String successTitle,
  String Function(T value)? successDetail,
  required String failTitle,
  /// A value: the step went another way after [error], nothing more to show.
  Future<T?> Function(Object error)? instead,
}) async {
  try {
    final value = await action();
    if (context.mounted) {
      await showResult(
        context,
        ok: true,
        title: successTitle,
        detail: successDetail?.call(value),
      );
    }
    return value;
  } catch (error) {
    if (instead != null) {
      final other = await instead(error);
      if (other != null) return other;
    }
    if (context.mounted) {
      await showResult(
        context,
        ok: false,
        title: failTitle,
        detail: friendlyError(error),
      );
    }
    return null;
  }
}
