import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../theme/app_design.dart';
import '../theme/ui_kit/busy_button.dart';

/// Shows the shared result card (mockup 08).
///
/// ✓ — green circle with a self-drawing check, title and detail; closes
/// itself after 1.6 s or on tap. ✗ — red circle with an X, the plain reason
/// and an OK button; never closes on its own.
Future<void> showResult(
  BuildContext context, {
  required bool ok,
  required String title,
  String? detail,
}) {
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: ok,
    barrierLabel: ok ? 'Close' : 'Result',
    barrierColor: const Color(0xB33D4757),
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (dialogContext, _, _) =>
        _ResultCard(ok: ok, title: title, detail: detail),
    transitionBuilder: (context, animation, _, child) =>
        FadeTransition(opacity: animation, child: child),
  );
}

class _ResultCard extends StatefulWidget {
  final bool ok;
  final String title;
  final String? detail;

  const _ResultCard({required this.ok, required this.title, this.detail});

  @override
  State<_ResultCard> createState() => _ResultCardState();
}

class _ResultCardState extends State<_ResultCard>
    with TickerProviderStateMixin {
  late final AnimationController _scale = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 250),
  );
  late final AnimationController _stroke = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 400),
  );
  Timer? _autoClose;

  @override
  void initState() {
    super.initState();
    _scale.forward();
    _stroke.forward();
    if (widget.ok) {
      _autoClose = Timer(const Duration(milliseconds: 1600), () {
        if (mounted) _close();
      });
    }
  }

  @override
  void dispose() {
    _autoClose?.cancel();
    _scale.dispose();
    _stroke.dispose();
    super.dispose();
  }

  void _close() {
    // While the card fades out it is no longer current: closing it a second
    // time would close the page below.
    if (ModalRoute.of(context)?.isCurrent ?? false) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion =
        MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final ok = widget.ok;
    final circleColor = ok ? AppDesign.chipGreenFill : AppDesign.chipRedFill;
    final strokeColor = ok ? AppDesign.amountGreen : AppDesign.amountRed;

    Widget icon = SizedBox(
      width: 76,
      height: 76,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Container(
            width: 76,
            height: 76,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: circleColor,
              border: Border.all(color: strokeColor, width: 3),
            ),
          ),
          if (reduceMotion)
            CustomPaint(
              key: ValueKey(ok ? 'result-icon-ok' : 'result-icon-fail'),
              size: const Size(38, 38),
              painter: ResultMarkPainter(ok: ok, progress: 1),
            )
          else
            AnimatedBuilder(
              animation: Listenable.merge([_scale, _stroke]),
              builder: (context, _) {
                final scale = Curves.easeOutBack.transform(
                  _scale.value.clamp(0.0, 1.0),
                );
                return Transform.scale(
                  scale: 0.6 + 0.4 * scale,
                  child: Opacity(
                    opacity: _scale.value.clamp(0.0, 1.0),
                    child: CustomPaint(
                      key: ValueKey(ok ? 'result-icon-ok' : 'result-icon-fail'),
                      size: const Size(38, 38),
                      painter: ResultMarkPainter(
                        ok: ok,
                        progress: _stroke.value,
                      ),
                    ),
                  ),
                );
              },
            ),
        ],
      ),
    );

    final card = Container(
      key: const ValueKey('result-card'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(28, 30, 28, 28),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF101828).withValues(alpha: 0.28),
            blurRadius: 40,
            offset: const Offset(0, 16),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          icon,
          const SizedBox(height: 18),
          Text(
            widget.title,
            textAlign: TextAlign.center,
            softWrap: true,
            style: TextStyle(
              color: AppDesign.textStrong,
              fontSize: 20,
              fontWeight: FontWeight.w700,
              fontFamily: AppDesign.fontBody,
              height: 1.2,
            ),
          ),
          if (widget.detail != null && widget.detail!.trim().isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              widget.detail!.trim(),
              textAlign: TextAlign.center,
              softWrap: true,
              style: TextStyle(
                color: AppDesign.textSecondary,
                fontSize: 13.5,
                fontWeight: FontWeight.w400,
                fontFamily: AppDesign.fontBody,
                height: 1.35,
              ),
            ),
          ],
          if (ok) ...[
            const SizedBox(height: 14),
            Text(
              'Closes by itself',
              style: TextStyle(
                color: AppDesign.textMuted,
                fontSize: 11,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ] else ...[
            const SizedBox(height: 20),
            SizedBox(
              width: 180,
              child: BusyButton(
                label: 'OK',
                style: BusyButtonStyle.outline,
                onPressed: () async => _close(),
              ),
            ),
          ],
        ],
      ),
    );

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Material(
            color: Colors.transparent,
            child: ok
                ? GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _close,
                    child: card,
                  )
                : card,
          ),
        ),
      ),
    );
  }
}

/// Draws the check (✓) or the cross (✗) stroke by stroke as [progress] goes
/// from 0 to 1.
class ResultMarkPainter extends CustomPainter {
  final bool ok;
  final double progress;

  const ResultMarkPainter({required this.ok, required this.progress});

  @override
  void paint(Canvas canvas, Size size) {
    final p = progress.clamp(0.0, 1.0);
    if (p <= 0) return;
    final paint = Paint()
      ..color = ok ? AppDesign.amountGreen : AppDesign.amountRed
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    if (ok) {
      final w = size.width;
      final h = size.height;
      final path = Path()
        ..moveTo(w * 0.16, h * 0.52)
        ..lineTo(w * 0.40, h * 0.76)
        ..lineTo(w * 0.84, h * 0.26);
      for (final metric in path.computeMetrics()) {
        canvas.drawPath(metric.extractPath(0, metric.length * p), paint);
      }
    } else {
      final w = size.width;
      final h = size.height;
      final path = Path()
        ..moveTo(w * 0.20, h * 0.20)
        ..lineTo(w * 0.80, h * 0.80)
        ..moveTo(w * 0.80, h * 0.20)
        ..lineTo(w * 0.20, h * 0.80);
      for (final metric in path.computeMetrics()) {
        canvas.drawPath(metric.extractPath(0, metric.length * p), paint);
      }
    }
  }

  @override
  bool shouldRepaint(ResultMarkPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.ok != ok;
}
