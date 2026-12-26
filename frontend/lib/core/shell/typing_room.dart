import 'package:flutter/widgets.dart';

/// Room to type in: a sideways phone with its keyboard open leaves about
/// 100 points, less than a page's own bars. The app is then laid out a little
/// higher than what is left and scrolls, with the field in sight.
///
/// Goes in the app's `builder`, so it holds for every page and dialog.
class TypingRoom extends StatefulWidget {
  final Widget? child;
  const TypingRoom({super.key, this.child});

  static const double lowest = 300;

  @override
  State<TypingRoom> createState() => _TypingRoomState();
}

class _TypingRoomState extends State<TypingRoom> {
  // The app moves in and out of the scroll view without starting again.
  final _app = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final app = KeyedSubtree(
      key: _app,
      child: widget.child ?? const SizedBox.shrink(),
    );
    final media = MediaQuery.of(context);
    final keyboard = media.viewInsets.bottom;
    if (keyboard == 0 || media.size.height - keyboard >= TypingRoom.lowest) {
      return app;
    }
    return Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: SingleChildScrollView(
        child: SizedBox(
          height: TypingRoom.lowest,
          child: MediaQuery(
            data: media.copyWith(
              size: Size(media.size.width, TypingRoom.lowest),
              viewInsets: media.viewInsets.copyWith(bottom: 0),
            ),
            child: app,
          ),
        ),
      ),
    );
  }
}
