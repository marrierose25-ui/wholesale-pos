import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/inventory.dart';

import '../../core/feedback/feedback.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';

/// Round 6 M13: voiding a purchase, shared by Purchased and the Register.

/// Short reference shown on cards, previews and prints.
String purchaseReference(DirectPurchase p) =>
    'DP-${p.id.substring(0, p.id.length < 8 ? p.id.length : 8).toUpperCase()}';

List<StatusChipData> purchaseVoidChips(DirectPurchase p) => [
  if (p.isVoided)
    const StatusChipData('Voided', tone: StatusTone.red)
  else if (p.isVoidPending)
    const StatusChipData('Void waiting', tone: StatusTone.amber)
  else if (p.voidStatus == 'REJECTED')
    const StatusChipData('Void rejected', tone: StatusTone.grey),
];

/// "Takes back 80 carton pasta and 60 carton macaroni, their cost and the
/// workers' pay."
String purchaseVoidEffect(DirectPurchase p) {
  final goods = [
    for (final l in p.lines)
      '${formatQty(l.quantityMilliunits, l.unit)} ${l.productName}',
  ];
  final list = goods.length < 2
      ? goods.join()
      : '${goods.sublist(0, goods.length - 1).join(', ')} and ${goods.last}';
  return "Takes back $list, their cost and the workers' pay.";
}

/// The owner voids at once, anyone else asks the owner. Returns true when
/// something changed.
Future<bool> showVoidPurchaseDialog(
  BuildContext context, {
  required DirectPurchaseRepository repository,
  required DirectPurchase purchase,
  required User user,
}) async {
  if (!await _allowed(context, repository, purchase.id) || !context.mounted) {
    return false;
  }
  final owner = user.role == 'OWNER';
  final reason = TextEditingController();
  final saved = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setLocal) => KitDialog(
        title: 'Void purchase',
        badge: owner
            ? null
            : const StatusChip('Owner approves', tone: StatusTone.amber),
        body: [
          Text(
            purchaseVoidEffect(purchase),
            style: TextStyle(
              color: AppDesign.textSecondary,
              fontSize: 13.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
          const SizedBox(height: 12),
          const KitLabel('Reason (required)'),
          KitTextField(
            fieldKey: const Key('purchase_void_reason'),
            controller: reason,
            maxLines: 3,
            autofocus: true,
            onChanged: (_) => setLocal(() {}),
          ),
        ],
        actions: [
          BusyButton(
            label: 'Cancel',
            style: BusyButtonStyle.outline,
            onPressed: () async => Navigator.of(dialogContext).pop(false),
          ),
          BusyButton(
            key: const Key('purchase_void_send'),
            label: owner ? 'Void purchase' : 'Send to owner',
            style: BusyButtonStyle.danger,
            onPressed: reason.text.trim().isEmpty
                ? null
                : () async {
                    final ok = await runAction<bool>(
                      dialogContext,
                      action: () async {
                        final act = owner
                            ? repository.voidPurchase
                            : repository.requestPurchaseVoid;
                        await act(
                          purchase.id,
                          reason: reason.text,
                          userId: user.id,
                        );
                        return true;
                      },
                      successTitle: owner
                          ? 'Purchase voided'
                          : 'Void sent to owner',
                      successDetail: (_) => purchaseReference(purchase),
                      failTitle: owner
                          ? 'Purchase not voided'
                          : 'Void not sent',
                    );
                    if (ok == true && dialogContext.mounted) {
                      Navigator.of(dialogContext).pop(true);
                    }
                  },
          ),
        ],
      ),
    ),
  );
  reason.dispose();
  return saved == true;
}

/// The owner's answer on a waiting request.
Future<bool> decidePurchaseVoid(
  BuildContext context, {
  required DirectPurchaseRepository repository,
  required DirectPurchase purchase,
  required User user,
  required bool approve,
}) async {
  if (approve &&
      (!await _allowed(context, repository, purchase.id) ||
          !context.mounted)) {
    return false;
  }
  final ok = await runAction<bool>(
    context,
    action: () async {
      final act = approve
          ? repository.approvePurchaseVoid
          : repository.rejectPurchaseVoid;
      await act(purchase.voidRequestId!, userId: user.id);
      return true;
    },
    successTitle: approve ? 'Purchase voided' : 'Void rejected',
    successDetail: (_) => purchaseReference(purchase),
    failTitle: approve ? 'Void not approved' : 'Void not rejected',
  );
  return ok == true;
}

/// False after telling the user why: the check failed or goods are sold.
Future<bool> _allowed(
  BuildContext context,
  DirectPurchaseRepository repository,
  String purchaseId,
) async {
  final PurchaseVoidCheck check;
  try {
    check = await repository.purchaseVoidCheck(purchaseId);
  } catch (error) {
    if (context.mounted) {
      await showResult(
        context,
        ok: false,
        title: 'Purchase not checked',
        detail: friendlyError(error),
      );
    }
    return false;
  }
  if (!check.isBlocked) return true;
  if (context.mounted) {
    await showDialog<void>(
      context: context,
      builder: (_) => _BlockedDialog(check),
    );
  }
  return false;
}

class _BlockedDialog extends StatelessWidget {
  final PurchaseVoidCheck check;
  const _BlockedDialog(this.check);

  @override
  Widget build(BuildContext context) {
    TextStyle text(Color color, {double size = 13.5, bool bold = false}) =>
        TextStyle(
          color: color,
          fontSize: size,
          fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
          fontFamily: AppDesign.fontBody,
        );
    return KitDialog(
      title: "This purchase can't be voided",
      body: [
        for (final line in check.lines)
          if (line.shortMilliunits > 0) ...[
            Text(
              'Some of its ${line.productName} is already sold',
              style: text(AppDesign.textStrong),
            ),
            const SizedBox(height: 6),
            for (final taker in check.takers)
              if (taker.productId == line.productId)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              taker.customerName,
                              style: text(AppDesign.textSecondary),
                            ),
                            Text(
                              taker.reference,
                              style: text(AppDesign.textMuted, size: 12),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Text(
                        formatQty(
                          taker.quantityMilliunits *
                              1000 ~/
                              line.unitFactorMilliunits,
                          line.unit,
                        ),
                        style: text(AppDesign.textStrong, bold: true),
                      ),
                    ],
                  ),
                ),
            const SizedBox(height: 10),
          ],
        Text(
          check.takers.isEmpty
              ? 'The store holds less than this purchase brought.'
              : 'Void these sales first. Then this purchase can be voided.',
          style: text(AppDesign.textStrong),
        ),
      ],
      actions: [
        BusyButton(
          label: 'Close',
          style: BusyButtonStyle.outline,
          onPressed: () async => Navigator.of(context).pop(),
        ),
      ],
    );
  }
}
