import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'period.dart';

/// Picker invoked for [DataPeriodPreset.custom]. Injectable so tests can
/// drive the custom-range path without tapping a calendar dialog.
typedef CustomRangePicker = Future<DateTimeRange?> Function(
  BuildContext context,
  DateTimeRange initialRange,
  DateTime firstDate,
  DateTime lastDate,
);

/// Compact calendar-icon button for the app bar's right side (Task 3.1).
///
/// Opens a sheet with Today, Yesterday, This week, This month, Last month and
/// Custom range, and writes the chosen business-day range into [controller].
class PeriodButton extends StatelessWidget {
  final PeriodController controller;
  final CustomRangePicker? pickCustomRange;

  const PeriodButton({
    super.key,
    required this.controller,
    this.pickCustomRange,
  });

  Future<void> _open(BuildContext context) async {
    final picked = await showAnchoredPanel<DataPeriodPreset>(
      context: context,
      panelBuilder: (panelContext, close) =>
          AnchoredOptionsPanel<DataPeriodPreset>(
            options: [
              for (final preset in DataPeriodPreset.values)
                AnchoredOption(value: preset, title: preset.label),
            ],
            close: close,
          ),
    );
    // The page can close while its period list is open.
    if (picked == null || !context.mounted) return;
    if (picked != DataPeriodPreset.custom) {
      controller.selectPreset(picked);
      return;
    }
    final now = controller.today;
    final current = controller.range;
    final initial = DateTimeRange(
      start: current.start,
      end: DateTime(current.end.year, current.end.month, current.end.day - 1),
    );
    final range = await (pickCustomRange ?? _defaultPicker)(
      context,
      initial,
      DateTime(2020),
      DateTime(now.year + 1, 12, 31),
    );
    if (range != null && context.mounted) {
      controller.selectCustom(range.start, range.end);
    }
  }

  static Future<DateTimeRange?> _defaultPicker(
    BuildContext context,
    DateTimeRange initialRange,
    DateTime firstDate,
    DateTime lastDate,
  ) {
    return showDateRangePicker(
      context: context,
      initialDateRange: initialRange,
      firstDate: firstDate,
      lastDate: lastDate,
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => Padding(
        padding: const EdgeInsets.only(right: 8),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(AppDesign.pillRadius),
            onTap: () => _open(context),
            child: Container(
              height: AppDesign.pillHeight,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: AppDesign.card,
                borderRadius: BorderRadius.circular(AppDesign.pillRadius),
                border: Border.all(color: AppDesign.fieldBorder),
                boxShadow: AppDesign.pillShadow,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    CupertinoIcons.calendar,
                    size: 15,
                    color: AppDesign.accent,
                  ),
                  const SizedBox(width: 6),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 130),
                    child: Text(
                      controller.label,
                      maxLines: 1,
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    CupertinoIcons.chevron_down,
                    size: 12,
                    color: AppDesign.textMuted,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
