import 'package:material_ui/material_ui.dart';

import '../app_design.dart';

/// Segmented control used for detail tabs (Items | Payments | Pickups |
/// Changes): grey track, white selected thumb with a soft shadow.
class AppSegmented extends StatelessWidget {
  final List<String> tabs;
  final int selectedIndex;
  final ValueChanged<int> onSelect;

  const AppSegmented({
    super.key,
    required this.tabs,
    required this.selectedIndex,
    required this.onSelect,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: AppDesign.tabTrack,
        borderRadius: BorderRadius.circular(AppDesign.pillRadius),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [for (var i = 0; i < tabs.length; i++) _segment(i)],
      ),
    );
  }

  Widget _segment(int i) {
    final selected = i == selectedIndex;
    return Semantics(
      button: true,
      selected: selected,
      label: tabs[i],
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onSelect(i),
        child: Container(
          height: 34,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: selected ? AppDesign.card : Colors.transparent,
            borderRadius: BorderRadius.circular(AppDesign.pillRadius),
            boxShadow: selected ? AppDesign.pillShadow : null,
          ),
          child: Text(
            tabs[i],
            maxLines: 1,
            style: TextStyle(
              color: selected ? AppDesign.textStrong : AppDesign.textMuted,
              fontSize: 13,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        ),
      ),
    );
  }
}
