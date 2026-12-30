import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'busy_button.dart';
import 'form_kit.dart';
import 'phone_kit.dart';

/// One item line of a cart or faktur on a phone: name, "2 kuntal × 8,500" and
/// the total. A tap opens a sheet to change it; a line just added opens by
/// itself so the quantity can be typed right away.
class PhoneLine extends StatefulWidget {
  final String name;

  /// "2 kuntal × 8,500", or what is still missing.
  final String detail;
  final String total;
  final Key? totalKey;

  /// Stock and other facts, shown in the sheet (and on the line when
  /// [warning] is set).
  final String stock;
  final String? warning;

  /// Red text on a line of its own, under the detail.
  final String? note;
  final Color? color;

  /// Null when the product has only one unit.
  final Widget? unit;
  final Widget? qty;
  final String priceLabel;
  final Widget? price;
  final VoidCallback? onRemove;
  final Widget? trailing;
  final bool openNow;

  const PhoneLine({
    super.key,
    required this.name,
    required this.detail,
    required this.total,
    this.totalKey,
    this.stock = '',
    this.warning,
    this.note,
    this.color,
    this.unit,
    this.qty,
    this.priceLabel = 'Price',
    this.price,
    this.onRemove,
    this.trailing,
    this.openNow = false,
  });

  @override
  State<PhoneLine> createState() => _PhoneLineState();
}

class _PhoneLineState extends State<PhoneLine> {
  /// The sheet lives on its own route: it follows the line through this.
  late final ValueNotifier<PhoneLine> _current = ValueNotifier(widget);

  @override
  void initState() {
    super.initState();
    if (widget.openNow) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _edit();
      });
    }
  }

  @override
  void didUpdateWidget(PhoneLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _current.value = widget;
    });
  }

  Future<void> _edit() async {
    FocusManager.instance.primaryFocus?.unfocus();
    ModalRoute<Object?>? sheet;
    final remove = await showDialog<bool>(
      context: context,
      builder: (context) => ValueListenableBuilder<PhoneLine>(
        valueListenable: _current,
        builder: (context, line, _) {
          sheet = ModalRoute.of(context);
          return KitDialog(
          title: line.name,
          body: [
            if (line.stock.isNotEmpty)
              Text(
                line.stock,
                style: AppDesign.body(
                  color: line.color ?? AppDesign.textSecondary,
                  fontSize: 13,
                ),
              ),
            if (line.unit != null) ...[
              const SizedBox(height: 14),
              const KitLabel('Unit'),
              line.unit!,
            ],
            if (line.qty != null) ...[
              const SizedBox(height: 16),
              Center(child: line.qty),
            ],
            if (line.price != null) ...[
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(child: Text(line.priceLabel)),
                  SizedBox(width: 150, child: line.price),
                ],
              ),
            ],
            const SizedBox(height: 14),
            SummaryRow('Total', line.total, bold: true),
          ],
          actions: [
            if (line.onRemove != null)
              BusyButton(
                label: 'Remove',
                style: BusyButtonStyle.outline,
                onPressed: () async => Navigator.of(context).pop(true),
              ),
            BusyButton(
              label: 'Done',
              onPressed: () async => Navigator.of(context).pop(false),
            ),
          ],
          );
        },
      ),
    );
    if (remove != true) return;
    // The line's fields are thrown away with it: wait until the sheet that
    // still shows them is gone.
    await sheet?.completed;
    if (mounted) widget.onRemove?.call();
  }

  @override
  Widget build(BuildContext context) => PhoneRow(
    widget.name,
    sub: widget.warning ?? widget.detail,
    subColor: widget.warning == null
        ? null
        : widget.color ?? AppDesign.amountAmber,
    chips: [
      if (widget.note != null)
        Text(
          widget.note!,
          style: AppDesign.body(color: AppDesign.amountRed, fontSize: 12.5),
        ),
    ],
    value: widget.total,
    valueKey: widget.totalKey,
    trailing: widget.trailing,
    onTap: widget.qty == null ? null : _edit,
  );
}
