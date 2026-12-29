import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'phone_kit.dart';

/// Segmented control used for detail tabs (Items | Payments | Pickups |
/// Changes): grey track, white selected thumb with a soft shadow.
class AppSegmented extends StatelessWidget {
  final List<String> tabs;
  final int selectedIndex;
  final ValueChanged<int> onSelect;

  /// Small numbers after the names. With them the control never scrolls: it
  /// shrinks a little on a narrow phone, so no choice is out of sight.
  final List<int?>? counts;

  /// The selected one in the app's blue instead of white.
  final bool blue;

  const AppSegmented({
    super.key,
    required this.tabs,
    required this.selectedIndex,
    required this.onSelect,
    this.counts,
    this.blue = false,
  });

  @override
  Widget build(BuildContext context) {
    // Scrolls sideways instead of overflowing when the labels (long counts,
    // large system text) are wider than the space it was given.
    return LayoutBuilder(
      builder: (context, constraints) {
        final track = _track();
        if (!constraints.maxWidth.isFinite) return track;
        if (counts != null) {
          return FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: isPhone(context) ? constraints.maxWidth : 0,
              ),
              child: track,
            ),
          );
        }
        if (isPhone(context)) {
          // Equal parts over the whole width.
          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: constraints.maxWidth),
              child: IntrinsicWidth(child: _track(fill: true)),
            ),
          );
        }
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: track,
        );
      },
    );
  }

  Widget _track({bool fill = false}) {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: AppDesign.tabTrack,
        borderRadius: BorderRadius.circular(AppDesign.pillRadius),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          for (var i = 0; i < tabs.length; i++)
            if (fill) Expanded(child: _segment(i)) else _segment(i),
        ],
      ),
    );
  }

  Widget _segment(int i) {
    final selected = i == selectedIndex;
    final count = counts?[i];
    final chosen = blue ? AppDesign.onBlue : AppDesign.textStrong;
    final name = Text(
      tabs[i],
      maxLines: 1,
      style: TextStyle(
        color: selected ? chosen : AppDesign.textMuted,
        fontSize: 13,
        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
        fontFamily: AppDesign.fontBody,
      ),
    );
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
          padding: EdgeInsets.symmetric(horizontal: counts == null ? 14 : 10),
          decoration: BoxDecoration(
            color: !selected
                ? Colors.transparent
                : blue
                ? AppDesign.blue
                : AppDesign.card,
            borderRadius: BorderRadius.circular(AppDesign.pillRadius),
            boxShadow: selected ? AppDesign.pillShadow : null,
          ),
          child: count == null
              ? name
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    name,
                    const SizedBox(width: 5),
                    Text(
                      '$count',
                      style: TextStyle(
                        color: selected && blue
                            ? chosen
                            : count == 0
                            ? AppDesign.textMuted
                            : AppDesign.primary,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}
