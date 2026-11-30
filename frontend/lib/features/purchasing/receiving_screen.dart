import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import 'purchasing_common.dart';

/// Dedicated receiving workflow for one purchase order. Every line shows
/// ordered / previously received / remaining quantities plus a "receive
/// now" amount; posting goes through
/// [PurchaseReceiptRepository.postReceipt] only — the UI never writes
/// stock, movements or outbox entries itself.
class ReceivingScreen extends StatefulWidget {
  final PurchaseReceiptRepository receiptRepository;
  final PurchaseOrder order;
  final PurchasingData data;
  final String userId;

  const ReceivingScreen({
    super.key,
    required this.receiptRepository,
    required this.order,
    required this.data,
    required this.userId,
  });

  @override
  State<ReceivingScreen> createState() => _ReceivingScreenState();
}

class _ReceivingLineDraft {
  final PurchaseOrderLine line;
  final TextEditingController qty = TextEditingController();

  _ReceivingLineDraft(this.line);

  void dispose() => qty.dispose();
}

class _ReceivingScreenState extends State<ReceivingScreen> {
  static const _uuid = Uuid();

  /// One idempotency key per receiving session: a retried post after an
  /// ambiguous failure returns the existing receipt instead of
  /// double-posting stock. The screen pops on success, so distinct
  /// deliveries always get distinct keys.
  late final String _receiptId = _uuid.v4();

  late final List<_ReceivingLineDraft> _lines;
  String? _storeId;
  final _overrideReason = TextEditingController();
  final _notes = TextEditingController();
  String? _error;
  bool _posting = false;

  @override
  void initState() {
    super.initState();
    _storeId = widget.order.storeId;
    _lines = [
      for (final line in widget.order.lines)
        if (line.outstandingMilliunits > 0) _ReceivingLineDraft(line),
    ];
  }

  @override
  void dispose() {
    for (final line in _lines) {
      line.dispose();
    }
    _overrideReason.dispose();
    _notes.dispose();
    super.dispose();
  }

  bool get _destinationOverridden => _storeId != widget.order.storeId;

  Future<void> _post() async {
    if (_storeId == null) {
      setState(() => _error = 'Pick a destination store.');
      return;
    }
    if (_destinationOverridden && _overrideReason.text.trim().isEmpty) {
      setState(
        () => _error =
            'Receiving into a different store requires an override reason.',
      );
      return;
    }
    final inputs = <ReceiptLineInput>[];
    for (final draft in _lines) {
      final text = draft.qty.text.trim();
      if (text.isEmpty) continue;
      final qty = MoneyUtils.stringToMilliunits(text);
      final label = productName(widget.data, draft.line.productId);
      if (qty == null || qty <= 0) {
        setState(() => _error = '$label: enter a positive quantity.');
        return;
      }
      if (qty > draft.line.outstandingMilliunits) {
        setState(
          () => _error =
              '$label: only ${MoneyUtils.milliunitsToString(draft.line.outstandingMilliunits)} outstanding.',
        );
        return;
      }
      inputs.add(
        ReceiptLineInput(orderLineId: draft.line.id, quantityMilliunits: qty),
      );
    }
    if (inputs.isEmpty) {
      setState(() => _error = 'Enter a quantity for at least one line.');
      return;
    }
    setState(() {
      _error = null;
      _posting = true;
    });
    try {
      await widget.receiptRepository.postReceipt(
        orderId: widget.order.id,
        storeId: _storeId!,
        lines: inputs,
        destinationOverrideReason: _destinationOverridden
            ? _overrideReason.text.trim()
            : null,
        notes: _notes.text.trim().isEmpty ? null : _notes.text.trim(),
        receiptId: _receiptId,
        userId: widget.userId,
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _posting = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final order = widget.order;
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
                    onTap: _posting ? null : () => Navigator.of(context).maybePop(),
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
                          'Receive stock',
                          style: TextStyle(
                            color: AppDesign.textHi,
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.4,
                          ),
                        ),
                        Text(
                          '${supplierName(widget.data, order.supplierId)} · '
                          '${storeName(widget.data, order.storeId)}',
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
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
                children: [
                  if (_lines.isEmpty)
                    PurchasingEmptyState(
                      icon: CupertinoIcons.checkmark_circle,
                      title: 'Nothing left to receive',
                      subtitle:
                          'Every line on this order has been fully received.',
                    )
                  else ...[
                    for (final draft in _lines)
                      _receiptLineCard(draft),
                    const SizedBox(height: 14),
                    PurchasingFieldLabel('Destination store'),
                    DropdownButtonFormField<String>(
                      initialValue: _storeId,
                      decoration: purchasingInputDecoration('Select store'),
                      items: [
                        for (final s in widget.data.stores)
                          DropdownMenuItem(value: s.id, child: Text(s.name)),
                      ],
                      onChanged: (v) => setState(() => _storeId = v),
                    ),
                    if (_destinationOverridden) ...[
                      const SizedBox(height: 12),
                      TextField(
                        controller: _overrideReason,
                        decoration: purchasingInputDecoration(
                          'Override reason *',
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    TextField(
                      controller: _notes,
                      maxLines: 2,
                      decoration: purchasingInputDecoration('Receipt notes'),
                    ),
                  ],
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      _error!,
                      style: TextStyle(color: AppDesign.danger, fontSize: 13),
                    ),
                  ],
                  if (_lines.isNotEmpty) ...[
                    const SizedBox(height: 18),
                    GlowButton(
                      label: 'Post receipt',
                      height: 48,
                      onPressed: _posting ? null : _post,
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

  Widget _receiptLineCard(_ReceivingLineDraft draft) {
    final line = draft.line;
    final name = productName(widget.data, line.productId);
    final unit = productUnit(widget.data, line.productId);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: PurchasingCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'Ordered ${MoneyUtils.milliunitsToString(line.orderedMilliunits)} · '
              'Received ${MoneyUtils.milliunitsToString(line.receivedMilliunits)} · '
              'Remaining ${MoneyUtils.milliunitsToString(line.outstandingMilliunits)} $unit',
              style: TextStyle(color: AppDesign.textLo, fontSize: 12),
            ),
            const SizedBox(height: 4),
            Text(
              'Unit cost ${MoneyUtils.formatBr(line.unitCostMinorUnits)}',
              style: TextStyle(color: AppDesign.textLo, fontSize: 12),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: draft.qty,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: purchasingInputDecoration('Qty received now'),
            ),
          ],
        ),
      ),
    );
  }
}
