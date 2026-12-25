import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import '../ui_kit/phone_band.dart';
import '../ui_kit/phone_kit.dart';
import 'typography.dart';

/// Rounded card with a title and a body. Deliberately has **no** subtitle
/// parameter so helper/subtitle text cannot creep back in (Task 3.1).
class SectionCard extends StatelessWidget {
  final String title;
  final Widget child;
  final EdgeInsetsGeometry padding;

  const SectionCard({
    super.key,
    required this.title,
    required this.child,
    this.padding = const EdgeInsets.all(14),
  });

  @override
  Widget build(BuildContext context) {
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: DataTypography.sectionTitle,
        ),
        const SizedBox(height: 10),
        child,
      ],
    );
    if (isPhone(context)) {
      return PhoneBand(
        child: Padding(padding: padding, child: body),
      );
    }
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: body,
    );
  }
}
