import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../theme/app_design.dart';

/// A line over the page while [missing] is true. In the browser a page can
/// miss a part when the internet blinks, and an old or empty number then looks
/// true. It covers every page, also those opened over another one.
class MissingDataNotice extends StatelessWidget {
  final ValueListenable<bool> missing;
  final Widget child;

  const MissingDataNotice({
    super.key,
    required this.missing,
    required this.child,
  });

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: missing,
    child: child,
    builder: (context, show, child) => Column(
      children: [
        if (show)
          Material(
            key: const Key('missing_data_notice'),
            color: AppDesign.chipAmberFill,
            child: SafeArea(
              bottom: false,
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Text(
                  'No internet. Numbers may be old or missing.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: AppDesign.chipAmberText,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
            ),
          ),
        Expanded(
          key: const ValueKey('page'),
          child: MediaQuery.removePadding(
            context: context,
            removeTop: show,
            child: child!,
          ),
        ),
      ],
    ),
  );
}
