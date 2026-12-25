import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import '../theme/app_design.dart';
import '../theme/ui_kit/ui_kit.dart';

/// One row on a take card (workers' To take, warehouse lists).
class TakeLine {
  final String id;
  final String name;
  final String unitLabel;

  /// Billed quantity in milliunits of [unitLabel].
  final int totalMilli;

  /// What is still to take, in the same unit.
  final int leftMilli;

  const TakeLine({
    required this.id,
    required this.name,
    required this.unitLabel,
    required this.totalMilli,
    required this.leftMilli,
  });

  bool get isDone => leftMilli <= 0;
}

String _qty(int milli, String unit) {
  final text = MoneyUtils.milliunitsToString(milli);
  return unit.isEmpty ? text : '$text $unit';
}

/// Give card (Round 3, D4/D5, mockups 04 and 15): customer (or store refill)
/// on top with the source line and document number, one row per item with
/// "6 of 10 kuntal left to give" or "Done ✓" and a green Give button, an
/// optional footer (warehouse "Finish list") and an optional ⋮ menu.
class TakeOrderCard extends StatelessWidget {
  final String title;
  final String? subtitle;
  final String? docNo;
  final List<StatusChipData> chips;
  final List<TakeLine> lines;
  final ValueChanged<TakeLine>? onTake;
  final Widget? footer;
  final Widget? menu;
  final VoidCallback? onOpen;

  const TakeOrderCard({
    super.key,
    required this.title,
    this.subtitle,
    this.docNo,
    this.chips = const [],
    required this.lines,
    this.onTake,
    this.footer,
    this.menu,
    this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    return KitCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: onOpen,
            child: Container(
              color: AppDesign.headerTint,
              padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          softWrap: true,
                          style: TextStyle(
                            color: AppDesign.textStrong,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                        if (subtitle != null && subtitle!.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              subtitle!,
                              softWrap: true,
                              style: TextStyle(
                                color: AppDesign.textMuted,
                                fontSize: 12,
                                fontFamily: AppDesign.fontBody,
                              ),
                            ),
                          ),
                        if (chips.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                for (final c in chips) StatusChip.fromData(c),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (docNo != null && docNo!.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(left: 8, top: 2),
                      child: Text(
                        docNo!,
                        style: AppDesign.data(
                          fontSize: 12.5,
                          weight: FontWeight.w600,
                          color: AppDesign.textSecondary,
                        ),
                      ),
                    ),
                  ?menu,
                ],
              ),
            ),
          ),
          for (final line in lines) _row(line),
          if (footer != null)
            Padding(padding: const EdgeInsets.all(12), child: footer),
        ],
      ),
    );
  }

  Widget _row(TakeLine line) {
    return Container(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: AppDesign.hairline)),
      ),
      padding: const EdgeInsets.fromLTRB(14, 10, 12, 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  line.name,
                  softWrap: true,
                  style: TextStyle(
                    color: AppDesign.textStrong,
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  line.isDone
                      ? 'Done ✓'
                      : '${MoneyUtils.milliunitsToString(line.leftMilli)} of '
                            '${_qty(line.totalMilli, line.unitLabel)} left to give',
                  style: TextStyle(
                    color: line.isDone
                        ? AppDesign.amountGreen
                        : AppDesign.textSecondary,
                    fontSize: 12.5,
                    fontWeight: line.isDone ? FontWeight.w700 : FontWeight.w500,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ],
            ),
          ),
          if (!line.isDone && onTake != null)
            _TakeButton(
              key: ValueKey('take_${line.id}'),
              onTap: () => onTake!(line),
            ),
        ],
      ),
    );
  }
}

class _TakeButton extends StatelessWidget {
  final VoidCallback onTap;

  const _TakeButton({super.key, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppDesign.amountGreen,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: const SizedBox(
          height: 44,
          width: 92,
          child: Center(
            child: Text(
              'Give',
              style: TextStyle(
                color: Colors.white,
                fontSize: 15,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Bottom sheet "Give sugar": −/+ stepper (starts at zero, max =
/// [maxMilli]) and a "Give" button. Returns the chosen quantity, or
/// null when dismissed. [onConfirm] runs inside the sheet so the button
/// shows its busy state; return false from it to keep the sheet open.
Future<int?> showTakeQuantitySheet(
  BuildContext context, {
  required String title,
  required String unitLabel,
  required int maxMilli,
  String confirmLabel = 'Give',
  String? caption,
  bool wholeOnly = false,
  required Future<bool> Function(int milli) onConfirm,
}) async {
  final controller = TextEditingController();
  var attempted = false;
  final result = await showModalBottomSheet<int>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (sheetContext) => StatefulBuilder(
      builder: (sheetContext, setLocal) {
        final milli = MoneyUtils.stringToMilliunits(controller.text.trim());
        String? problem;
        if (controller.text.trim().isEmpty) {
          if (attempted) problem = 'Type how many.';
        } else if (milli == null || milli <= 0) {
          problem = 'Enter a quantity above 0.';
        } else if (milli > maxMilli) {
          problem = 'Only ${_qty(maxMilli, unitLabel)} left.';
        } else if (wholeOnly && milli % 1000 != 0) {
          problem = 'Enter a whole number.';
        }
        return Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(sheetContext).bottom,
          ),
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Container(
                margin: const EdgeInsets.all(12),
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
                decoration: BoxDecoration(
                  color: AppDesign.card,
                  borderRadius: BorderRadius.circular(20),
                  boxShadow: AppDesign.softCardShadow,
                ),
                child: SafeArea(
                  top: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: Container(
                          width: 40,
                          height: 4,
                          decoration: BoxDecoration(
                            color: AppDesign.hairline,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        title,
                        style: TextStyle(
                          color: AppDesign.textStrong,
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        caption ?? 'Up to ${_qty(maxMilli, unitLabel)}',
                        style: TextStyle(
                          color: AppDesign.textMuted,
                          fontSize: 13,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                      const SizedBox(height: 16),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          QtyStepper(
                            controller: controller,
                            fieldKey: const Key('take_qty_field'),
                            min: 0,
                            max: maxMilli,
                            fieldWidth: 110,
                            onChanged: (_) => setLocal(() {}),
                          ),
                          const SizedBox(width: 10),
                          Text(
                            unitLabel,
                            style: TextStyle(
                              color: AppDesign.textSecondary,
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              fontFamily: AppDesign.fontBody,
                            ),
                          ),
                        ],
                      ),
                      if (problem != null) ...[
                        const SizedBox(height: 10),
                        Text(
                          problem,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: AppDesign.amountAmber,
                            fontSize: 12.5,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                      ],
                      const SizedBox(height: 18),
                      BusyButton(
                        key: const Key('take_confirm'),
                        label: confirmLabel,
                        big: true,
                        onPressed: () async {
                                if (controller.text.trim().isEmpty) {
                                  setLocal(() => attempted = true);
                                  return;
                                }
                                if (problem != null) return;
                                final ok = await onConfirm(milli!);
                                if (ok && sheetContext.mounted) {
                                  Navigator.of(sheetContext).pop(milli);
                                }
                              },
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
  WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
  return result;
}

/// Small grey activity indicator used while a take list loads.
class TakeLoading extends StatelessWidget {
  const TakeLoading({super.key});

  @override
  Widget build(BuildContext context) =>
      const Center(child: CupertinoActivityIndicator());
}

/// Small green per-row Give button (Item | Ordered | Given | Left | [Give] on
/// the warehouse detail screens).
class GiveButton extends StatelessWidget {
  final VoidCallback onTap;

  const GiveButton({super.key, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppDesign.amountGreen,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: const SizedBox(
          height: 36,
          width: 62,
          child: Center(
            child: Text(
              'Give',
              style: TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
