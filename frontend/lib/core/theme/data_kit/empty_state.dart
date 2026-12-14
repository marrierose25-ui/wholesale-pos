import 'package:material_ui/material_ui.dart';

import 'typography.dart';

/// One short line when a list or section has nothing to show. No illustration
/// and no paragraph.
class EmptyState extends StatelessWidget {
  final String message;

  const EmptyState(this.message, {super.key});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          message,
          textAlign: TextAlign.center,
          style: DataTypography.bodyMuted,
        ),
      ),
    );
  }
}
