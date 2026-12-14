import 'package:material_ui/material_ui.dart';

import '../app_design.dart';

/// Horizontally scrollable pill tabs (Task 3.1).
///
/// The selected pill is filled with [AppDesign.primary]; unselected pills sit
/// on [AppDesign.tabTrack]. The scroll controller lives in the state so a
/// parent rebuild keeps the user's horizontal scroll position. Each pill is a
/// button with selected semantics and accepts keyboard activation (Enter/Space
/// through [InkWell]).
class PillTabBar extends StatefulWidget {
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
  State<PillTabBar> createState() => _PillTabBarState();
}

class _PillTabBarState extends State<PillTabBar> {
  final ScrollController _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      controller: _scroll,
      scrollDirection: Axis.horizontal,
      padding: widget.padding,
      child: Row(
        children: [
          for (var i = 0; i < widget.tabs.length; i++)
            Padding(
              padding: EdgeInsets.only(
                right: i == widget.tabs.length - 1 ? 0 : 8,
              ),
              child: _pill(i),
            ),
        ],
      ),
    );
  }

  Widget _pill(int i) {
    final selected = i == widget.selectedIndex;
    final label = widget.tabs[i];
    return Semantics(
      key: ValueKey('data-kit-pill-sem-$i'),
      button: true,
      selected: selected,
      label: label,
      onTap: () => widget.onSelected(i),
      excludeSemantics: true,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(AppDesign.radiusPill),
          onTap: () => widget.onSelected(i),
          child: Container(
            key: ValueKey('data-kit-pill-$i'),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: selected ? AppDesign.primary : AppDesign.tabTrack,
              borderRadius: BorderRadius.circular(AppDesign.radiusPill),
              border: Border.all(
                color: selected ? AppDesign.primary : AppDesign.stroke,
              ),
            ),
            child: Text(
              label,
              maxLines: 1,
              style: TextStyle(
                color: selected ? AppDesign.onPrimary : AppDesign.textLo,
                fontSize: 13,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
