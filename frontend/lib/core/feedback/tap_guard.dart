import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Swallows taps for a moment after a page or dialog opens or closes, so the
/// second tap of a quick double tap can not open the same page twice or hit
/// whatever appears under the finger.
///
/// Use both parts on the app: [observer] in `navigatorObservers` and the
/// widget itself in `builder`.
class TapGuard extends SingleChildRenderObjectWidget {
  const TapGuard({super.key, super.child});

  static const Duration window = Duration(milliseconds: 300);
  static final Stopwatch _sinceMove = Stopwatch();
  static bool get blocked =>
      _sinceMove.isRunning && _sinceMove.elapsed < window;

  static NavigatorObserver observer() => _TapGuardObserver();

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderTapGuard();
}

class _RenderTapGuard extends RenderProxyBox {
  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) =>
      TapGuard.blocked
      ? size.contains(position)
      : super.hitTest(result, position: position);
}

class _TapGuardObserver extends NavigatorObserver {
  void _moved() => TapGuard._sinceMove
    ..reset()
    ..start();

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    // The first page of the app is not a move.
    if (previousRoute != null) _moved();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => _moved();

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      _moved();
}

final Set<Object> _running = {};

/// Runs [action] unless the same [key] is still running: for taps that load
/// something before they open a page, where a second tap would open it twice.
Future<void> once(Object key, Future<void> Function() action) async {
  if (!_running.add(key)) return;
  try {
    await action();
  } finally {
    _running.remove(key);
  }
}
