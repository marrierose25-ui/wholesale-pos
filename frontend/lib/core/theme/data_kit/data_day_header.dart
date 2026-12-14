import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'typography.dart';

/// Date header for a day-grouped list: day title over a muted secondary line
/// (e.g. "Today · 2 sales"), with an optional right-aligned amount. Opaque
/// background so it stays readable when pinned.
class DataDayHeader extends StatelessWidget {
  final String title;
  final String? secondary;
  final String? trailing;
  final VoidCallback? onTap;

  const DataDayHeader({
    super.key,
    required this.title,
    this.secondary,
    this.trailing,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final content = Container(
      decoration: BoxDecoration(
        color: AppDesign.card,
        border: Border(bottom: BorderSide(color: AppDesign.stroke)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: DataTypography.sectionTitle,
                ),
                if (secondary != null)
                  Text(
                    secondary!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: DataTypography.caption,
                  ),
              ],
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: 8),
            Text(
              trailing!,
              maxLines: 1,
              style: AppDesign.data(fontSize: 14, weight: FontWeight.w700),
            ),
          ],
          if (onTap != null) ...[
            const SizedBox(width: 2),
            Icon(
              CupertinoIcons.chevron_right,
              color: AppDesign.textFaint,
              size: 16,
            ),
          ],
        ],
      ),
    );
    if (onTap == null) return content;
    return Material(
      color: AppDesign.card,
      child: InkWell(onTap: onTap, child: content),
    );
  }
}

/// Pinned sliver delegate for a [DataDayHeader].
class DataDayHeaderDelegate extends SliverPersistentHeaderDelegate {
  final Widget child;
  final double height;

  const DataDayHeaderDelegate({required this.child, this.height = 64});

  @override
  double get minExtent => height;

  @override
  double get maxExtent => height;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    return SizedBox(height: height, child: child);
  }

  @override
  bool shouldRebuild(DataDayHeaderDelegate oldDelegate) =>
      oldDelegate.height != height || oldDelegate.child != child;
}
