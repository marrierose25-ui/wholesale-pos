import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../app_design.dart';

/// One pill in an [AppPillBar]. [count] renders a small count badge.
class AppPillItem {
  final String label;
  final int? count;

  const AppPillItem(this.label, {this.count});
}

/// Horizontally scrollable row of filter/tab pills. Every pill has a 1 px
/// border and a soft shadow; the selected pill is solid green with white
/// text. Keeps its horizontal scroll position across rebuilds, exposes
/// button/selected semantics and supports keyboard activation.
class AppPillBar extends StatefulWidget {
  final List<AppPillItem> items;
  final int selectedIndex;
  final ValueChanged<int> onSelect;
  final EdgeInsetsGeometry padding;

  const AppPillBar({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.onSelect,
    this.padding = EdgeInsets.zero,
  });

  @override
  State<AppPillBar> createState() => _AppPillBarState();
}

class _AppPillBarState extends State<AppPillBar> {
  final ScrollController _scroll = ScrollController();

  final GlobalKey _selected = GlobalKey();

  @override
  void initState() {
    super.initState();
    _showSelected();
  }

  @override
  void didUpdateWidget(AppPillBar old) {
    super.didUpdateWidget(old);
    if (old.selectedIndex != widget.selectedIndex) _showSelected();
  }

  /// The chosen pill is never left half off the edge.
  void _showSelected() => WidgetsBinding.instance.addPostFrameCallback((_) {
    final pill = _selected.currentContext;
    if (!mounted || pill == null || !_scroll.hasClients) return;
    final at = RenderAbstractViewport.of(pill.findRenderObject()!);
    final box = pill.findRenderObject()!;
    final start = at.getOffsetToReveal(box, 0).offset - 24;
    final end = at.getOffsetToReveal(box, 1).offset + 24;
    final max = _scroll.position.maxScrollExtent;
    if (_scroll.offset > start) {
      _scroll.jumpTo(start.clamp(0, max));
    } else if (_scroll.offset < end) {
      _scroll.jumpTo(end.clamp(0, max));
    }
  });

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
          for (var i = 0; i < widget.items.length; i++)
            Padding(
              key: i == widget.selectedIndex ? _selected : null,
              padding: EdgeInsets.only(
                right: i == widget.items.length - 1 ? 0 : 8,
              ),
              child: _pill(i),
            ),
        ],
      ),
    );
  }

  Widget _pill(int i) {
    final selected = i == widget.selectedIndex;
    final item = widget.items[i];
    final fill = selected ? AppDesign.primary : AppDesign.card;
    final textColor = selected ? AppDesign.onPrimary : AppDesign.textStrong;
    return Semantics(
      key: ValueKey('data-kit-pill-sem-$i'),
      button: true,
      selected: selected,
      label: item.label,
      onTap: () => widget.onSelect(i),
      excludeSemantics: true,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(AppDesign.pillRadius),
          onTap: () => widget.onSelect(i),
          child: Container(
            key: ValueKey('data-kit-pill-$i'),
            height: AppDesign.pillHeight,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: fill,
              borderRadius: BorderRadius.circular(AppDesign.pillRadius),
              border: Border.all(
                color: selected ? AppDesign.primary : AppDesign.fieldBorder,
              ),
              boxShadow: AppDesign.pillShadow,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  item.label,
                  maxLines: 1,
                  style: TextStyle(
                    color: textColor,
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
                if (item.count != null) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: selected
                          ? Colors.white.withValues(alpha: 0.22)
                          : AppDesign.chipGreyFill,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '${item.count}',
                      style: TextStyle(
                        color: selected
                            ? AppDesign.onPrimary
                            : AppDesign.textSecondary,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        fontFamily: AppDesign.fontBody,
                        height: 1.2,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
