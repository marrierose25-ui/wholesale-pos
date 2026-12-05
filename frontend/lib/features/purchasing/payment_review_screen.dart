import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import 'purchasing_common.dart';
import 'direct_purchase_draft.dart';
import 'purchase_items_screen.dart';

/// One validated purchase line ready to post: parsed quantity (milliunits),
/// unit price (minor units) and the exact integer line total.
class _ReviewLine {
  final PurchaseItemRow row;
  final int quantityMilliunits;
  final int unitCostMinorUnits;
  final int totalMinorUnits;

  const _ReviewLine({
    required this.row,
    required this.quantityMilliunits,
    required this.unitCostMinorUnits,
    required this.totalMinorUnits,
  });
}

/// Direct Purchase — step 3: Payment & Review.
///
/// Re-reads the shared draft rows, validates every entered line with exact
/// integer money math, shows the receiving store, payment method and grand
/// total, then posts through [DirectPurchaseRepository.createPurchase] —
/// the single atomic boundary that also moves stock. Confirmation stays
/// disabled until every entered row is valid and a payment method is picked;
/// [DirectPurchaseDraft.purchaseId] makes retries idempotent.
class PaymentReviewScreen extends StatefulWidget {
  final DirectPurchaseDraft draft;
  final Store store;
  final DirectPurchaseRepository repository;
  final String userId;

  const PaymentReviewScreen({
    super.key,
    required this.draft,
    required this.store,
    required this.repository,
    required this.userId,
  });

  @override
  State<PaymentReviewScreen> createState() => _PaymentReviewScreenState();
}

class _PaymentReviewScreenState extends State<PaymentReviewScreen> {
  static const _methods = <(String, String)>[
    ('CASH', 'Cash'),
    ('BANK', 'Bank'),
    ('LOAN', 'Loan'),
  ];

  String? _paymentMethod;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    // Restore the method chosen on an earlier visit to this step — the
    // draft owns it so back/forward navigation cannot lose the selection.
    _paymentMethod = widget.draft.paymentMethod;
  }

  /// Parses every non-empty draft row into display lines while recording the
  /// first validation failure. Confirm stays disabled while [invalidReason]
  /// is non-null — matching the repository's own rules so the button never
  /// enables a doomed post, yet valid lines still render for review.
  ({List<_ReviewLine> lines, String? invalidReason}) get _review {
    final lines = <_ReviewLine>[];
    String? invalidReason;
    for (final row in widget.draft.rows) {
      final touched = row.product != null ||
          row.quantity.text.trim().isNotEmpty ||
          row.price.text.trim().isNotEmpty;
      if (!touched) continue;
      void fail(String reason) => invalidReason ??= reason;
      final product = row.product;
      if (product == null) {
        fail('Select a product on every row.');
        continue;
      }
      final qty = MoneyUtils.stringToMilliunits(row.quantity.text.trim());
      if (qty == null || qty <= 0) {
        fail('Enter a quantity greater than zero.');
        continue;
      }
      final price = MoneyUtils.stringToMinorUnits(row.price.text.trim());
      if (price == null || price < 0) {
        fail('Enter a valid unit price.');
        continue;
      }
      final total = MoneyUtils.tryLineTotalMinorUnits(price, qty);
      if (total == null) {
        fail('A line total is too large.');
        continue;
      }
      lines.add(
        _ReviewLine(
          row: row,
          quantityMilliunits: qty,
          unitCostMinorUnits: price,
          totalMinorUnits: total,
        ),
      );
    }
    if (lines.isEmpty && invalidReason == null) {
      invalidReason = 'Add at least one item.';
    }
    return (lines: lines, invalidReason: invalidReason);
  }

  int get _grandTotal {
    var sum = 0;
    for (final l in _review.lines) {
      sum += l.totalMinorUnits;
    }
    return sum;
  }

  bool get _canConfirm {
    final r = _review;
    return !_busy &&
        _paymentMethod != null &&
        r.invalidReason == null &&
        widget.draft.store != null;
  }

  Future<void> _confirm() async {
    if (!_canConfirm) return;
    final review = _review;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.repository.createPurchase(
        storeId: widget.store.id,
        paymentMethod: _paymentMethod!,
        lines: [
          for (final l in review.lines)
            DirectPurchaseLineInput(
              productId: l.row.productId!,
              quantityMilliunits: l.quantityMilliunits,
              unitCostMinorUnits: l.unitCostMinorUnits,
            ),
        ],
        purchaseId: widget.draft.purchaseId,
        userId: widget.userId,
      );
      // Acknowledgment happens in the owning flow AFTER the success result
      // is delivered — the durable intent is dropped there, never here,
      // so a crash in between is recovered as an already-committed purchase.
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final review = _review;
    final selectedIndex = _methods.indexWhere((m) => m.$1 == _paymentMethod);
    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _header(),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _itemsSection(review.lines),
                    const SizedBox(height: 16),
                    _storeCard(),
                    const SizedBox(height: 16),
                    _paymentSection(selectedIndex),
                    const SizedBox(height: 16),
                    _totalRow(review),
                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        _error!,
                        style: TextStyle(color: AppDesign.danger, fontSize: 13),
                      ),
                    ],
                    const SizedBox(height: 20),
                    _confirmButton(review.invalidReason),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _header() {
    return Container(
      height: 53,
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          Pressable(
            onTap: _busy ? null : () => Navigator.of(context).maybePop(),
            child: Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppDesign.cardSoft,
                border: Border.all(color: AppDesign.stroke),
              ),
              child: Icon(
                CupertinoIcons.back,
                size: 18,
                color: AppDesign.textLo,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              'Payment & Review',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 17,
                fontWeight: FontWeight.w700,
                height: 1.2,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionLabel(String text) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(
          text,
          style: TextStyle(
            color: AppDesign.textLo,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
      );

  Widget _itemsSection(List<_ReviewLine> lines) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel('Items'),
        if (lines.isEmpty)
          Text(
            'No items yet — go back and add products.',
            style: TextStyle(color: AppDesign.textLo, fontSize: 13),
          )
        else
          for (final l in lines) ...[
            PurchasingCard(
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l.row.product!.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: AppDesign.textHi,
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          '${MoneyUtils.milliunitsToString(l.quantityMilliunits)} ${l.row.unit} × '
                          '${MoneyUtils.formatBr(l.unitCostMinorUnits)}',
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  Text(
                    MoneyUtils.formatBr(l.totalMinorUnits),
                    style: TextStyle(
                      color: AppDesign.textHi,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
          ],
      ],
    );
  }

  Widget _storeCard() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel('Receiving store'),
        PurchasingCard(
          child: Row(
            children: [
              Icon(
                CupertinoIcons.house,
                size: 18,
                color: AppDesign.accent,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  widget.store.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: AppDesign.textHi,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _paymentSection(int selectedIndex) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel('Payment method'),
        PillTabs(
          labels: [for (final m in _methods) m.$2],
          selected: selectedIndex,
          onSelect: (i) => setState(() {
            _paymentMethod = _methods[i].$1;
            widget.draft.paymentMethod = _paymentMethod;
            _error = null;
          }),
        ),
      ],
    );
  }

  Widget _totalRow(({List<_ReviewLine> lines, String? invalidReason}) review) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: AppDesign.cardSoft,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: Row(
        children: [
          Text(
            'Grand total',
            style: TextStyle(
              color: AppDesign.textHi,
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
          const Spacer(),
          Text(
            MoneyUtils.formatBr(_grandTotal),
            style: TextStyle(
              color: AppDesign.textHi,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }

  Widget _confirmButton(String? invalidReason) {
    final enabled = _canConfirm;
    return SizedBox(
      width: double.infinity,
      height: 46,
      child: FilledButton(
        style: FilledButton.styleFrom(
          backgroundColor: AppDesign.accent,
          disabledBackgroundColor: AppDesign.cardSoft,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
          ),
        ),
        onPressed: enabled ? _confirm : null,
        child: _busy
            ? const CupertinoActivityIndicator()
            : Text(
                invalidReason ?? 'Confirm Purchase',
                style: TextStyle(
                  color: enabled ? AppDesign.onBlue : AppDesign.textFaint,
                  fontWeight: FontWeight.w600,
                ),
              ),
      ),
    );
  }
}
