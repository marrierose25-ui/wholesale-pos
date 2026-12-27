import 'dart:math';

import 'package:flutter/widgets.dart';

/// Room to type in: a sideways phone with its keyboard open leaves about
/// 100 points, less than a page's own bars. The app is then laid out a little
/// higher than what is left and scrolls, with the field in sight.
///
/// Goes in the app's `builder`, so it holds for every page and dialog.
class TypingRoom extends StatelessWidget {
  final Widget? child;
  const TypingRoom({super.key, this.child});

  static const double lowest = 300;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final keyboard = media.viewInsets.bottom;
    final tight =
        keyboard > 0 && media.size.height - keyboard < TypingRoom.lowest;
    final scrolling = ScrollConfiguration.of(context);
    // The same widgets with and without the keyboard: moving the whole app to
    // another place while it is being laid out breaks an open menu.
    return Padding(
      padding: EdgeInsets.only(bottom: tight ? keyboard : 0),
      child: ScrollConfiguration(
        behavior: scrolling.copyWith(scrollbars: false, overscroll: false),
        child: SingleChildScrollView(
          primary: false,
          physics: const ClampingScrollPhysics(),
          // A window lets go of the keyboard's place slowly, after the phone
          // was turned. It has room for that until it is done.
          child: TweenAnimationBuilder<double>(
            tween: Tween(end: tight ? 0 : keyboard),
            duration: Duration(milliseconds: tight || keyboard == 0 ? 100 : 0),
            child: ScrollConfiguration(
              behavior: scrolling,
              child: child ?? const SizedBox.shrink(),
            ),
            builder: (_, extra, app) {
              final height = tight
                  ? TypingRoom.lowest + extra
                  : max(media.size.height, TypingRoom.lowest + extra);
              return SizedBox(
                height: height,
                child: MediaQuery(
                  data: tight
                      ? media.copyWith(
                          size: Size(media.size.width, height),
                          viewInsets: media.viewInsets.copyWith(bottom: 0),
                        )
                      : media,
                  child: app!,
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
