import 'package:cupertino_ui/cupertino_ui.dart';

import '../theme/ui_kit/round_icon_button.dart';

/// Brings in what the other devices did; true when something came. Set by the
/// native shell only: the browser reads the cloud itself.
Future<bool> Function()? fetchFromOtherDevices;

/// Shows what is on this device at once, then what the other devices sent.
Future<void> refreshNow(
  BuildContext context,
  Future<void> Function() load,
) async {
  await load();
  final news = await fetchFromOtherDevices?.call() ?? false;
  if (news && context.mounted) await load();
}

/// The ↻ button of the top bar. It turns while it works.
class RefreshButton extends StatefulWidget {
  final Future<void> Function() onRefresh;

  /// Runs first; false stops the refresh.
  final Future<bool> Function()? before;

  const RefreshButton({super.key, required this.onRefresh, this.before});

  @override
  State<RefreshButton> createState() => _RefreshButtonState();
}

class _RefreshButtonState extends State<RefreshButton> {
  bool _busy = false;

  Future<void> _press() async {
    if (!(await widget.before?.call() ?? true) || !mounted) return;
    setState(() => _busy = true);
    try {
      await Future.wait([
        refreshNow(context, widget.onRefresh),
        // Long enough to see that the press did something.
        Future<void>.delayed(const Duration(milliseconds: 400)),
      ]);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Stack(
    alignment: Alignment.center,
    children: [
      Opacity(
        opacity: _busy ? 0.3 : 1,
        child: RoundIconButton(
          icon: CupertinoIcons.arrow_clockwise,
          tooltip: 'Refresh',
          onTap: _busy ? null : _press,
        ),
      ),
      if (_busy) const IgnorePointer(child: CupertinoActivityIndicator()),
    ],
  );
}
