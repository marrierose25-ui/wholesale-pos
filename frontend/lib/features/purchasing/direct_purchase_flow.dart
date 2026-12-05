import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import 'select_store_screen.dart';
import 'payment_review_screen.dart';
import 'purchase_items_screen.dart';
import 'direct_purchase_draft.dart';

/// Direct Purchase — the three-step flow root: Purchase Items → Select
/// Store → Payment & Review.
///
/// This widget owns the [DirectPurchaseDraft] so the rows, store and payment
/// method survive back/forward navigation between the pushed step routes.
/// It renders the first step; each subsequent step is pushed on the
/// navigator and returns its result, which is written back into the draft.
/// A successful confirm pops the whole flow; the caller refreshes.
class DirectPurchaseFlow extends StatefulWidget {
  /// Active catalogue products for the item picker.
  final List<Product> products;

  /// Stores loaded through the inventory repository by the parent.
  final List<Store> stores;

  /// The direct-purchase write boundary — never touched by the UI directly
  /// beyond [DirectPurchaseRepository.createPurchase].
  final DirectPurchaseRepository repository;

  /// Id of the signed-in user posting the purchase.
  final String userId;

  const DirectPurchaseFlow({
    super.key,
    required this.products,
    required this.stores,
    required this.repository,
    required this.userId,
  });

  @override
  State<DirectPurchaseFlow> createState() => _DirectPurchaseFlowState();
}

class _DirectPurchaseFlowState extends State<DirectPurchaseFlow> {
  final DirectPurchaseDraft _draft = DirectPurchaseDraft();

  /// Set when the durable-intent recovery check itself fails. The flow
  /// shows a blocking error with Retry instead of the items step — a new
  /// purchase must never be confirmed while pending state is unknown.
  bool _recoveryFailed = false;

  @override
  void initState() {
    super.initState();
    _recoverPending();
  }

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }

  /// Restart-safe recovery: the repository durably records every purchase
  /// intent before submit, so an app restart can resolve what happened.
  /// Committed purchases are acknowledged once the notice is shown, then
  /// their records are dropped; uncommitted intents are offered for repost
  /// under their ORIGINAL purchase id — an identical retry returns the
  /// existing transaction, a conflicting one is rejected by the
  /// repository. Dismissing the prompt keeps the intent pending.
  Future<void> _recoverPending() async {
    DirectPurchaseRecovery recovery;
    try {
      recovery = await widget.repository.recoverPendingPurchases();
    } catch (_) {
      // Recovery failure is VISIBLE and blocking: the durable record may
      // be corrupt, and proceeding could hide an unfinished purchase. The
      // record itself is never touched — it stays for diagnosis/retry.
      if (mounted) setState(() => _recoveryFailed = true);
      return;
    }
    if (!mounted) return;
    if (recovery.committed.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            recovery.committed.length == 1
                ? 'An earlier purchase was already recorded.'
                : '${recovery.committed.length} earlier purchases were '
                    'already recorded.',
          ),
        ),
      );
      // The outcome has now been delivered to the user — safe to drop the
      // durable intents. A crash before this completes merely re-reports
      // them as committed on the next recovery pass.
      for (final purchase in recovery.committed) {
        try {
          await widget.repository.discardPendingPurchase(purchase.id);
        } catch (_) {
          // A surviving intent self-heals: next recovery reports it again.
        }
      }
    }
    for (final intent in recovery.pending) {
      if (!mounted) return;
      final post = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Unfinished purchase'),
          content: Text(
            'A purchase from an earlier session was never confirmed.\n\n'
            '${_intentSummary(intent)}\n\n'
            'Post it now under the original transaction id?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Discard'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Post now'),
            ),
          ],
        ),
      );
      if (!mounted || post == null) return;
      if (post) {
        try {
          await widget.repository.createPurchase(
            storeId: intent.storeId,
            paymentMethod: intent.paymentMethod,
            lines: intent.lines,
            notes: intent.notes,
            purchaseId: intent.purchaseId,
            userId: intent.userId,
          );
          await widget.repository.discardPendingPurchase(intent.purchaseId);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Purchase posted.')),
            );
          }
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Purchase failed: $e')),
            );
          }
        }
      } else {
        await widget.repository.discardPendingPurchase(intent.purchaseId);
      }
    }
  }

  static String _intentSummary(PendingDirectPurchase intent) {
    var total = 0;
    var totalOk = true;
    for (final line in intent.lines) {
      final t = MoneyUtils.tryLineTotalMinorUnits(
        line.unitCostMinorUnits,
        line.quantityMilliunits,
      );
      if (t == null) {
        totalOk = false;
        break;
      }
      total += t;
    }
    final items = '${intent.lines.length} '
        'item${intent.lines.length == 1 ? '' : 's'}';
    return totalOk ? '$items · ${MoneyUtils.formatBr(total)}' : items;
  }

  void _retryRecovery() {
    setState(() => _recoveryFailed = false);
    _recoverPending();
  }

  Widget _recoveryErrorScaffold() {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Could not check for unfinished purchases.\n'
                  'Please try again before posting anything new.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppDesign.textLo, fontSize: 14),
                ),
                const SizedBox(height: 20),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppDesign.accent,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(18),
                    ),
                  ),
                  onPressed: _retryRecovery,
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_recoveryFailed) return _recoveryErrorScaffold();
    return PurchaseItemsScreen(
      products: widget.products,
      rows: _draft.rows,
      onNext: _goToStore,
    );
  }

  Future<void> _goToStore() async {
    final store = await Navigator.of(context).push<Store>(
      MaterialPageRoute(
        builder: (_) => SelectStoreScreen(
          stores: widget.stores,
          selected: _draft.store,
        ),
      ),
    );
    if (store == null || !mounted) return;
    _draft.store = store;

    final posted = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => PaymentReviewScreen(
          draft: _draft,
          store: store,
          repository: widget.repository,
          userId: widget.userId,
        ),
      ),
    );
    if (posted == true) {
      // Deliver the success result to the caller FIRST — only then is the
      // purchase acknowledged and safe to drop the durable intent. A crash
      // before the discard leaves a committed intent that the next
      // recovery reports as already-recorded; it can never double-post.
      final purchaseId = _draft.purchaseId;
      if (mounted) Navigator.of(context).maybePop(true);
      try {
        await widget.repository.discardPendingPurchase(purchaseId);
      } catch (_) {
        // A surviving intent self-heals on the next recovery pass.
      }
    }
  }
}
