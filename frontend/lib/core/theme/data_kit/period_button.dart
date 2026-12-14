import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'period.dart';
import 'typography.dart';

/// Picker invoked for [DataPeriodPreset.custom]. Injectable so tests can
/// drive the custom-range path without tapping a calendar dialog.
typedef CustomRangePicker =
    Future<DateTimeRange?> Function(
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
    final picked = await showModalBottomSheet<DataPeriodPreset>(
      context: context,
      backgroundColor: AppDesign.card,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final preset in DataPeriodPreset.values)
                InkWell(
                  key: ValueKey('data-kit-period-option-${preset.name}'),
                  onTap: () => Navigator.of(sheetContext).pop(preset),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 12,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            preset.label,
                            style: DataTypography.body,
                          ),
                        ),
                        if (controller.preset == preset)
                          Icon(
                            CupertinoIcons.checkmark,
                            size: 16,
                            color: AppDesign.primary,
                          ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    if (picked == null) return;
    if (picked != DataPeriodPreset.custom) {
      controller.selectPreset(picked);
      return;
    }
    if (!context.mounted) return;
    final now = controller.today;
    final current = controller.range;
    final initial = DateTimeRange(
      start: current.start,
      end: DateTime(
        current.end.year,
        current.end.month,
        current.end.day - 1,
      ),
    );
    final range = await (pickCustomRange ?? _defaultPicker)(
      context,
      initial,
      DateTime(2020),
      DateTime(now.year + 1, 12, 31),
    );
    if (range != null) controller.selectCustom(range.start, range.end);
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
            borderRadius: BorderRadius.circular(AppDesign.radiusPill),
            onTap: () => _open(context),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: AppDesign.card,
                borderRadius: BorderRadius.circular(AppDesign.radiusPill),
                border: Border.all(color: AppDesign.stroke),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    CupertinoIcons.calendar,
                    size: 14,
                    color: AppDesign.textLo,
                  ),
                  const SizedBox(width: 5),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 110),
                    child: Text(
                      controller.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(
                    CupertinoIcons.chevron_down,
                    size: 12,
                    color: AppDesign.textLo,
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
