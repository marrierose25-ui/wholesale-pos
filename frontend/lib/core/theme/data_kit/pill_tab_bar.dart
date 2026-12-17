import 'package:material_ui/material_ui.dart';

import '../ui_kit/app_pill.dart';

/// Backwards-compatible alias for the Round 3 [AppPillBar]. Kept so older
/// call sites and tests keep working; new screens use [AppPillBar] directly.
class PillTabBar extends StatelessWidget {
  final List<String> tabs;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final EdgeInsetsGeometry padding;

  const PillTabBar({
    super.key,
    required this.tabs,
    required this.selectedIndex,
    required this.onSelected,
    this.padding = const EdgeInsets.symmetric(horizontal: 16),
  });

  @override
  Widget build(BuildContext context) {
    return AppPillBar(
      items: [for (final tab in tabs) AppPillItem(tab)],
      selectedIndex: selectedIndex,
      onSelect: onSelected,
      padding: padding,
    );
  }
}
