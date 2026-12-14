import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'typography.dart';

/// One bar in a [DataBarChart]: a local business day and a minor-unit value.
class DataBarPoint {
  final DateTime day;
  final int valueMinor;

  const DataBarPoint({required this.day, required this.valueMinor});
}

/// Compact bar chart drawn with a [CustomPainter] (Task 3.2) — no chart
/// dependency. Primary bars use [AppDesign.primary]; the optional [overlay]
/// (profit per day) is drawn as a second series line in [AppDesign.blue].
/// Tapping a bar reports its day through [onBarTap].
class DataBarChart extends StatelessWidget {
  final List<DataBarPoint> bars;
  final List<DataBarPoint>? overlay;
  final ValueChanged<DateTime>? onBarTap;
  final double height;

  /// Series labels shown in a compact legend above the chart.
  final String? barLabel;
  final String? overlayLabel;

  const DataBarChart({
    super.key,
    required this.bars,
    this.overlay,
    this.onBarTap,
    this.height = 140,
    this.barLabel,
    this.overlayLabel,
  });

  @override
  Widget build(BuildContext context) {
    final chart = Semantics(
      label: 'Bar chart',
      child: SizedBox(
        height: height,
        width: double.infinity,
        child: LayoutBuilder(
          builder: (context, constraints) => GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) {
              if (bars.isEmpty || onBarTap == null) return;
              final slot = constraints.maxWidth / bars.length;
              final index = (details.localPosition.dx / slot)
                  .floor()
                  .clamp(0, bars.length - 1);
              onBarTap!(bars[index].day);
            },
            child: CustomPaint(
              painter: _DataBarChartPainter(
                bars: bars,
                overlay: overlay,
                barColor: AppDesign.primary,
                overlayColor: AppDesign.blue,
                gridColor: AppDesign.stroke,
              ),
              size: Size(constraints.maxWidth, height),
            ),
          ),
        ),
      ),
    );
    final showOverlayLabel = overlayLabel != null && overlay != null;
    if (barLabel == null && !showOverlayLabel) return chart;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            if (barLabel != null) ...[
              Container(width: 8, height: 8, color: AppDesign.primary),
              const SizedBox(width: 4),
              Text(barLabel!, style: DataTypography.caption),
            ],
            if (barLabel != null && showOverlayLabel)
              const SizedBox(width: 12),
            if (showOverlayLabel) ...[
              Container(width: 12, height: 2, color: AppDesign.blue),
              const SizedBox(width: 4),
              Text(overlayLabel!, style: DataTypography.caption),
            ],
          ],
        ),
        const SizedBox(height: 6),
        chart,
      ],
    );
  }
}

class _DataBarChartPainter extends CustomPainter {
  final List<DataBarPoint> bars;
  final List<DataBarPoint>? overlay;
  final Color barColor;
  final Color overlayColor;
  final Color gridColor;

  const _DataBarChartPainter({
    required this.bars,
    required this.overlay,
    required this.barColor,
    required this.overlayColor,
    required this.gridColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (bars.isEmpty || size.width <= 0 || size.height <= 0) return;
    var maxValue = 0;
    var minValue = 0;
    for (final bar in bars) {
      maxValue = math.max(maxValue, bar.valueMinor);
    }
    for (final point in overlay ?? const <DataBarPoint>[]) {
      maxValue = math.max(maxValue, point.valueMinor);
      minValue = math.min(minValue, point.valueMinor);
    }
    final span = math.max(maxValue - minValue, 1);
    double yFor(int value) =>
        size.height - (value - minValue) / span * size.height;

    // Zero baseline.
    final baseline = yFor(0);
    canvas.drawLine(
      Offset(0, baseline),
      Offset(size.width, baseline),
      Paint()
        ..color = gridColor
        ..strokeWidth = 1,
    );

    final slot = size.width / bars.length;
    final barWidth = math.max(2.0, slot * 0.55);
    final barPaint = Paint()..color = barColor;
    for (var i = 0; i < bars.length; i++) {
      final value = bars[i].valueMinor;
      final top = yFor(value);
      final left = slot * i + (slot - barWidth) / 2;
      final rect = Rect.fromLTRB(
        left,
        math.min(top, baseline),
        left + barWidth,
        math.max(top, baseline),
      );
      if (rect.height > 0) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(3)),
          barPaint,
        );
      }
    }

    final points = overlay;
    if (points != null && points.length >= 2) {
      final path = Path();
      for (var i = 0; i < points.length; i++) {
        final x = slot * i + slot / 2;
        final y = yFor(points[i].valueMinor);
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      canvas.drawPath(
        path,
        Paint()
          ..color = overlayColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..strokeJoin = StrokeJoin.round,
      );
      final dotPaint = Paint()..color = overlayColor;
      for (var i = 0; i < points.length; i++) {
        canvas.drawCircle(
          Offset(slot * i + slot / 2, yFor(points[i].valueMinor)),
          2,
          dotPaint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_DataBarChartPainter oldDelegate) {
    if (oldDelegate.barColor != barColor ||
        oldDelegate.overlayColor != overlayColor ||
        oldDelegate.gridColor != gridColor) {
      return true;
    }
    if (oldDelegate.bars.length != bars.length ||
        (oldDelegate.overlay?.length ?? -1) != (overlay?.length ?? -1)) {
      return true;
    }
    for (var i = 0; i < bars.length; i++) {
      if (oldDelegate.bars[i].day != bars[i].day ||
          oldDelegate.bars[i].valueMinor != bars[i].valueMinor) {
        return true;
      }
    }
    final oldOverlay = oldDelegate.overlay;
    final newOverlay = overlay;
    if (oldOverlay != null && newOverlay != null) {
      for (var i = 0; i < newOverlay.length; i++) {
        if (oldOverlay[i].day != newOverlay[i].day ||
            oldOverlay[i].valueMinor != newOverlay[i].valueMinor) {
          return true;
        }
      }
    }
    return false;
  }
}
