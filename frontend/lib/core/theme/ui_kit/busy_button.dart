import 'package:material_ui/material_ui.dart';

import '../app_design.dart';

/// Action button that locks on the first tap: while [onPressed] runs it
/// ignores further taps and shows a small spinner. A double tap can never
/// save twice.
enum BusyButtonStyle { primary, blue, danger, outline }

class BusyButton extends StatefulWidget {
  final String label;
  final Future<void> Function()? onPressed;
  final BusyButtonStyle style;
  final bool big;
  final IconData? icon;

  const BusyButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.style = BusyButtonStyle.primary,
    this.big = false,
    this.icon,
  });

  @override
  State<BusyButton> createState() => _BusyButtonState();
}

class _BusyButtonState extends State<BusyButton> {
  bool _busy = false;

  Future<void> _handleTap() async {
    final action = widget.onPressed;
    if (_busy || action == null) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (_) {
      // Errors are surfaced by the caller's action (e.g. runAction).
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    final height = widget.big ? 52.0 : 44.0;
    final (bg, fg, border) = switch (widget.style) {
      BusyButtonStyle.primary => (
        AppDesign.primary,
        Colors.white,
        AppDesign.primary,
      ),
      BusyButtonStyle.blue => (AppDesign.blue, Colors.white, AppDesign.blue),
      BusyButtonStyle.danger => (
        AppDesign.amountRed,
        Colors.white,
        AppDesign.amountRed,
      ),
      BusyButtonStyle.outline => (
        AppDesign.card,
        AppDesign.textStrong,
        AppDesign.fieldBorder,
      ),
    };

    return Semantics(
      button: true,
      enabled: enabled && !_busy,
      label: widget.label,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(AppDesign.pillRadius),
          onTap: (_busy || !enabled) ? null : _handleTap,
          child: Opacity(
            opacity: enabled ? 1 : 0.5,
            child: Container(
              height: height,
              padding: const EdgeInsets.symmetric(horizontal: 20),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(AppDesign.pillRadius),
                border: Border.all(color: border),
                boxShadow: widget.style == BusyButtonStyle.outline
                    ? null
                    : AppDesign.pillShadow,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (_busy) ...[
                    SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        valueColor: AlwaysStoppedAnimation<Color>(fg),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ] else if (widget.icon != null) ...[
                    Icon(widget.icon, size: 17, color: fg),
                    const SizedBox(width: 8),
                  ],
                  Flexible(
                    child: Text(
                      widget.label,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      style: TextStyle(
                        color: fg,
                        fontSize: widget.big ? 15.5 : 13.5,
                        fontWeight: FontWeight.w700,
                        fontFamily: AppDesign.fontBody,
                        height: 1.15,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
