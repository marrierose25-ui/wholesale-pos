import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import 'screen_edges.dart';

/// Tells the app where the phone's round corners and home bar are when it runs
/// from the home screen, where the page reaches every edge (see
/// `web/index.html`). Flutter 3.47 reports no such edges in the browser.
///
/// Web-only: reached from `main_web.dart` alone.
class WebScreenEdges extends StatefulWidget {
  final Widget child;
  const WebScreenEdges({super.key, required this.child});

  @override
  State<WebScreenEdges> createState() => _WebScreenEdgesState();
}

class _WebScreenEdgesState extends State<WebScreenEdges> {
  final _probe = web.HTMLDivElement();

  @override
  void initState() {
    super.initState();
    _probe.style.cssText =
        'position:fixed;visibility:hidden;pointer-events:none;'
        'padding:env(safe-area-inset-top,0px) env(safe-area-inset-right,0px) '
        'env(safe-area-inset-bottom,0px) env(safe-area-inset-left,0px)';
    web.document.body!.append(_probe);
  }

  @override
  void dispose() {
    _probe.remove();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Rebuilds with every change of size, so a turned phone is read again.
    final media = MediaQuery.of(context);
    final css = web.window.getComputedStyle(_probe);
    double px(String value) =>
        double.tryParse(value.replaceAll('px', '')) ?? 0;
    return ScreenEdges(
      edges: EdgeInsets.fromLTRB(
        max(media.viewPadding.left, px(css.paddingLeft)),
        max(media.viewPadding.top, px(css.paddingTop)),
        max(media.viewPadding.right, px(css.paddingRight)),
        max(media.viewPadding.bottom, px(css.paddingBottom)),
      ),
      child: widget.child,
    );
  }
}
