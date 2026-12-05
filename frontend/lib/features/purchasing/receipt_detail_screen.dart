import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import '../../core/utils/date_formatter.dart';
import 'purchasing_common.dart';

/// Read-only detail for one posted goods receipt. Receipts are immutable —
/// there are deliberately no edit or delete controls here.
class PurchaseReceiptDetailScreen extends StatefulWidget {
  final PurchaseReceiptRepository repository;
  final PurchaseReceipt receipt;
  final PurchasingData data;

  /// Optional deep-link back to the linked purchase order.
  final VoidCallback? onOpenOrder;

  const PurchaseReceiptDetailScreen({
    super.key,
    required this.repository,
    required this.receipt,
    required this.data,
    this.onOpenOrder,
  });

  @override
  State<PurchaseReceiptDetailScreen> createState() =>
      _PurchaseReceiptDetailScreenState();
}

class _PurchaseReceiptDetailScreenState
    extends State<PurchaseReceiptDetailScreen> {
  late Future<List<PurchaseReceiptLine>> _linesFuture;

  @override
  void initState() {
    super.initState();
    // Hydrated receipts already carry their lines; fall back to the
    // repository for backends that return headers only.
    _linesFuture = widget.receipt.lines.isNotEmpty
        ? Future.value(widget.receipt.lines)
        : widget.repository.getReceiptLines(widget.receipt.id);
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.receipt;
    final order = orderById(widget.data, r.orderId);
    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Row(
                children: [
                  Pressable(
                    onTap: () => Navigator.of(context).maybePop(),
                    child: Container(
                      width: 40,
                      height: 40,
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
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Goods receipt',
                          style: TextStyle(
                            color: AppDesign.textHi,
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.4,
                          ),
                        ),
                        Text(
                          formatAddisDateTime(r.receivedAt),
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
                children: [
                  PurchasingCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _row('Received into', storeName(widget.data, r.storeId)),
                        _row('Received by', r.receivedBy),
                        if (order != null)
                          _row('Purchase order', orderTitle(widget.data, order)),
                        if (r.destinationOverrideReason != null)
                          _row(
                            'Destination override',
                            r.destinationOverrideReason!,
                          ),
                        if ((r.notes ?? '').isNotEmpty)
                          _row('Notes', r.notes!),
                        const SizedBox(height: 6),
                        Text(
                          'Receipts are immutable once posted.',
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  FutureBuilder<List<PurchaseReceiptLine>>(
                    future: _linesFuture,
                    builder: (context, snapshot) {
                      if (snapshot.connectionState != ConnectionState.done) {
                        return const Padding(
                          padding: EdgeInsets.all(24),
                          child: Center(child: CupertinoActivityIndicator()),
                        );
                      }
                      if (snapshot.hasError) {
                        return Padding(
                          padding: const EdgeInsets.all(16),
                          child: Text(
                            '${snapshot.error}',
                            style: TextStyle(color: AppDesign.danger),
                          ),
                        );
                      }
                      final lines = snapshot.data!;
                      if (lines.isEmpty) {
                        return Text(
                          'No lines on this receipt.',
                          style: TextStyle(color: AppDesign.textLo),
                        );
                      }
                      return Column(
                        children: [
                          for (final line in lines) ...[
                            PurchasingCard(
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          productName(widget.data, line.productId),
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
                                          '${MoneyUtils.milliunitsToString(line.quantityMilliunits)} '
                                          '${productUnit(widget.data, line.productId)} × '
                                          '${MoneyUtils.formatBr(line.unitCostMinorUnits)}',
                                          style: TextStyle(
                                            color: AppDesign.textLo,
                                            fontSize: 12,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  Text(
                                    MoneyUtils.formatBr(
                                      MoneyUtils.tryLineTotalMinorUnits(
                                            line.unitCostMinorUnits,
                                            line.quantityMilliunits,
                                          ) ??
                                          0,
                                    ),
                                    style: TextStyle(
                                      color: AppDesign.textHi,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 10),
                          ],
                        ],
                      );
                    },
                  ),
                  if (widget.onOpenOrder != null && order != null) ...[
                    const SizedBox(height: 6),
                    GlowButton(
                      label: 'View purchase order',
                      height: 44,
                      onPressed: widget.onOpenOrder,
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(String label, String value) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 130,
              child: Text(
                label,
                style: TextStyle(color: AppDesign.textLo, fontSize: 12),
              ),
            ),
            Expanded(
              child: Text(
                value,
                style: TextStyle(color: AppDesign.textHi, fontSize: 13),
              ),
            ),
          ],
        ),
      );
}
