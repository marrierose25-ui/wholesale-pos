import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'round_icon_button.dart';

/// One row in a [MoreMenu].
class MoreMenuItem {
  final String label;
  final VoidCallback? onTap;
  final bool danger;
  final bool enabled;
  final Color? dot;

  const MoreMenuItem({
    required this.label,
    this.onTap,
    this.danger = false,
    this.enabled = true,
    this.dot,
  });
}

/// The ⋮ button plus its anchored dropdown panel. The panel opens directly
/// under the button, right-aligned, on phone and desktop alike (never a
/// bottom sheet). Danger items are red and preceded by a divider.
class MoreMenu extends StatelessWidget {
  final List<MoreMenuItem> items;
  final String tooltip;

  const MoreMenu({super.key, required this.items, this.tooltip = 'More'});

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Builder(
      builder: (anchorContext) => RoundIconButton(
        key: const ValueKey('more-menu-button'),
        icon: CupertinoIcons.ellipsis,
        tooltip: tooltip,
        onTap: () => showMoreMenu(anchorContext, items),
      ),
    );
  }
}

/// Opens the anchored panel for [items] below the widget whose context is
/// passed as [context]. Dismisses on an outside tap.
Future<void> showMoreMenu(BuildContext context, List<MoreMenuItem> items) {
  final anchorBox = context.findRenderObject();
  if (anchorBox is! RenderBox || !anchorBox.hasSize) {
    return Future<void>.value();
  }
  final overlay = Overlay.of(context);
  final overlayBox = overlay.context.findRenderObject();
  if (overlayBox is! RenderBox) return Future<void>.value();

  final anchorTopLeft = anchorBox.localToGlobal(
    Offset.zero,
    ancestor: overlayBox,
  );
  final anchorSize = anchorBox.size;
  final screen = MediaQuery.sizeOf(context);
  const edge = 8.0;
  const gap = 6.0;

  final panelWidth = (screen.width - edge * 2).clamp(0.0, 228.0);
  final left = (anchorTopLeft.dx + anchorSize.width - panelWidth)
      .clamp(
        edge,
        (screen.width - panelWidth - edge).clamp(edge, double.infinity),
      )
      .toDouble();

  final dangerCount = items.where((i) => i.danger).length;
  final estimatedHeight =
      12.0 + items.length * 42.0 + (dangerCount > 0 ? 9.0 : 0.0);
  final spaceBelow =
      screen.height - anchorTopLeft.dy - anchorSize.height - gap - edge;
  final openAbove =
      spaceBelow < estimatedHeight && anchorTopLeft.dy > spaceBelow;
  final top = openAbove ? null : anchorTopLeft.dy + anchorSize.height + gap;
  final bottom = openAbove ? screen.height - anchorTopLeft.dy + gap : null;

  final completer = Completer<void>();
  late final OverlayEntry entry;
  LocalHistoryEntry? back;
  late final KeyEventCallback onEscape;
  // False when it was closed already: a second quick tap does nothing.
  bool close() {
    if (completer.isCompleted) return false;
    completer.complete();
    HardwareKeyboard.instance.removeHandler(onEscape);
    entry.remove();
    back?.remove();
    return true;
  }

  onEscape = (event) =>
      event is KeyDownEvent &&
      event.logicalKey == LogicalKeyboardKey.escape &&
      close();
  HardwareKeyboard.instance.addHandler(onEscape);

  // Back closes the menu first, not the page below it.
  final route = ModalRoute.of(context);
  if (route != null) {
    back = LocalHistoryEntry(impliesAppBarDismissal: false, onRemove: close);
    route.addLocalHistoryEntry(back);
  }

  entry = OverlayEntry(
    builder: (overlayContext) => Stack(
      children: [
        Positioned.fill(
          // MouseRegion: no hover or tooltip from what lies under it.
          child: MouseRegion(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: close,
            ),
          ),
        ),
        Positioned(
          left: left,
          top: top,
          bottom: bottom,
          width: panelWidth,
          child: Material(
            type: MaterialType.transparency,
            child: _MoreMenuPanel(items: items, onClose: close),
          ),
        ),
      ],
    ),
  );
  overlay.insert(entry);
  return completer.future;
}

class _MoreMenuPanel extends StatelessWidget {
  final List<MoreMenuItem> items;
  final bool Function() onClose;

  const _MoreMenuPanel({required this.items, required this.onClose});

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    var dangerDividerAdded = false;
    for (final item in items) {
      if (item.danger && !dangerDividerAdded && rows.isNotEmpty) {
        rows.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Container(height: 1, color: AppDesign.hairline),
          ),
        );
      }
      if (item.danger) dangerDividerAdded = true;
      final color = item.danger
          ? AppDesign.amountRed
          : (item.enabled ? AppDesign.textStrong : AppDesign.textMuted);
      final dotColor =
          item.dot ??
          (item.danger ? AppDesign.amountRed : AppDesign.textStrong);
      rows.add(
        Semantics(
          button: true,
          enabled: item.enabled,
          label: item.label,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: item.enabled
                  ? () {
                      if (onClose()) item.onTap?.call();
                    }
                  : null,
              child: Opacity(
                opacity: item.enabled ? 1 : 0.45,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 11,
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: dotColor,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          item.label,
                          maxLines: 2,
                          softWrap: true,
                          style: TextStyle(
                            color: color,
                            fontSize: 13.5,
                            fontWeight: item.danger
                                ? FontWeight.w600
                                : FontWeight.w500,
                            fontFamily: AppDesign.fontBody,
                            height: 1.2,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        border: Border.all(color: AppDesign.cardBorder),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF101828).withValues(alpha: 0.16),
            blurRadius: 24,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: rows),
    );
  }
}
