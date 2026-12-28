import 'dart:math';

import 'package:flutter/widgets.dart';

/// Hands [edges] to every page as its safe area. The sides of a sideways phone
/// are left out of the page; top and bottom are for the page to fill.
class ScreenEdges extends StatelessWidget {
  final EdgeInsets edges;
  final Widget child;
  const ScreenEdges({super.key, required this.edges, required this.child});

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final safe = EdgeInsets.only(top: edges.top, bottom: edges.bottom);
    return Padding(
      padding: EdgeInsets.only(left: edges.left, right: edges.right),
      child: MediaQuery(
        data: media.copyWith(
          size: Size(
            max(0, media.size.width - edges.horizontal),
            media.size.height,
          ),
          viewPadding: safe,
          // An open keyboard covers the home bar.
          padding: safe.copyWith(
            bottom: max(0, safe.bottom - media.viewInsets.bottom),
          ),
        ),
        child: child,
      ),
    );
  }
}
