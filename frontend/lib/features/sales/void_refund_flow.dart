import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import '../../core/theme/app_theme.dart';

/// Runs a void (direct or an approved request) and, when the customer already
/// repaid part of a credit sale, asks the owner twice before refunding
/// (owner decision 2026-12-13). [action] is called with `false` first; if the
/// repository answers [VoidRefundRequiredException], the two confirmations
/// are shown and [action] runs again with `true`.
///
/// Returns true when the void went through, false when the owner backed out
/// of the refund. Any other error propagates to the caller.
Future<bool> runVoidWithRefundConfirmation(
  BuildContext context,
  Future<void> Function(bool refundConfirmed) action,
) async {
  try {
    await action(false);
    return true;
  } on VoidRefundRequiredException catch (e) {
    if (!context.mounted) return false;
    final amount = MoneyUtils.formatBr(e.refundMinorUnits);
    final first = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Refund the customer?'),
        content: Text(
          'The customer already paid $amount towards this credit sale. '
          'Voiding it will refund $amount in cash from the drawer.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    if (first != true || !context.mounted) return false;
    final second = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Confirm refund'),
        content: Text(
          'Give $amount back to the customer now and void the sale? '
          'This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text('Refund $amount and void'),
          ),
        ],
      ),
    );
    if (second != true) return false;
    await action(true);
    return true;
  }
}
