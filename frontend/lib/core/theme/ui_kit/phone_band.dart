import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../app_design.dart';

/// A phone page is plain full-width bands, not cards. [PhoneBand] stands in
/// for a card's box: when it is as wide as the page (less the page's own side
/// padding) it reaches both screen edges; in a narrower place, such as half a
/// row, it stays a small rounded box.
class PhoneBand extends SingleChildRenderObjectWidget {
  final Color? color;
  final Color? borderColor;

  const PhoneBand({
    super.key,
    this.color,
    this.borderColor,
    required Widget super.child,
  });

  @override
  RenderPhoneBand createRenderObject(BuildContext context) => RenderPhoneBand(
    screenWidth: MediaQuery.sizeOf(context).width,
    color: color ?? AppDesign.card,
    line: borderColor ?? AppDesign.hairline,
  );

  @override
  void updateRenderObject(BuildContext context, RenderPhoneBand renderObject) {
    renderObject
      ..screenWidth = MediaQuery.sizeOf(context).width
      ..color = color ?? AppDesign.card
      ..line = borderColor ?? AppDesign.hairline;
  }
}

/// A card's box: [decoration] on a computer, a [PhoneBand] on a phone.
class CardBox extends StatelessWidget {
  final EdgeInsetsGeometry? padding;
  final BoxDecoration decoration;
  final Clip clipBehavior;
  final Widget child;

  const CardBox({
    super.key,
    this.padding,
    required this.decoration,
    this.clipBehavior = Clip.none,
    required this.child,
  });

  @override
  Widget build(BuildContext context) => MediaQuery.sizeOf(context).width < 600
      ? PhoneBand(
          color: decoration.color,
          child: Padding(padding: padding ?? EdgeInsets.zero, child: child),
        )
      : Container(
          padding: padding,
          decoration: decoration,
          clipBehavior: clipBehavior,
          child: child,
        );
}

class RenderPhoneBand extends RenderShiftedBox {
  /// The widest side padding a page uses, both sides together.
  static const double _pagePadding = 48;

  double _screenWidth;
  Color _color;
  Color _line;
  bool _full = false;

  RenderPhoneBand({
    required this._screenWidth,
    required this._color,
    required this._line,
    RenderBox? child,
  }) : super(child);

  set screenWidth(double v) {
    if (v == _screenWidth) return;
    _screenWidth = v;
    markNeedsLayout();
  }

  set color(Color v) {
    if (v == _color) return;
    _color = v;
    markNeedsPaint();
  }

  set line(Color v) {
    if (v == _line) return;
    _line = v;
    markNeedsPaint();
  }

  /// A band inside a band keeps to its place.
  bool get _nested {
    for (RenderObject? p = parent; p != null; p = p.parent) {
      if (p is RenderPhoneBand) return true;
    }
    return false;
  }

  bool _fills(BoxConstraints c) =>
      c.maxWidth.isFinite &&
      _screenWidth - c.maxWidth <= _pagePadding &&
      !_nested;

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    if (!_fills(constraints)) return child!.getDryLayout(constraints);
    final size = child!.getDryLayout(
      BoxConstraints.tightFor(width: _screenWidth),
    );
    return constraints.constrain(Size(constraints.maxWidth, size.height));
  }

  @override
  void performLayout() {
    _full = _fills(constraints);
    if (!_full) {
      child!.layout(constraints, parentUsesSize: true);
      size = child!.size;
      (child!.parentData! as BoxParentData).offset = Offset.zero;
      return;
    }
    child!.layout(
      BoxConstraints(
        minWidth: _screenWidth,
        maxWidth: _screenWidth,
        minHeight: constraints.minHeight,
        maxHeight: constraints.maxHeight,
      ),
      parentUsesSize: true,
    );
    size = constraints.constrain(
      Size(constraints.maxWidth, child!.size.height),
    );
    (child!.parentData! as BoxParentData).offset = Offset(
      (size.width - _screenWidth) / 2,
      0,
    );
  }

  Rect get _box => _full
      ? Rect.fromLTWH(
          (size.width - _screenWidth) / 2,
          0,
          _screenWidth,
          size.height,
        )
      : Offset.zero & size;

  // The band is drawn over the page's side padding, so taps there count too.
  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!_box.contains(position)) return false;
    if (hitTestChildren(result, position: position)) {
      result.add(BoxHitTestEntry(this, position));
      return true;
    }
    return false;
  }

  @override
  Rect get paintBounds => _box;

  @override
  void paint(PaintingContext context, Offset offset) {
    final rect = _box.shift(offset);
    final fill = Paint()..color = _color;
    final edge = Paint()
      ..color = _line
      ..style = PaintingStyle.stroke;
    if (_full) {
      context.canvas
        ..drawRect(rect, fill)
        ..drawLine(rect.topLeft, rect.topRight, edge)
        ..drawLine(rect.bottomLeft, rect.bottomRight, edge);
      super.paint(context, offset);
      return;
    }
    final shape = RRect.fromRectAndRadius(
      rect,
      const Radius.circular(AppDesign.cardRadius),
    );
    context.canvas
      ..drawRRect(shape, fill)
      ..drawRRect(shape, edge);
    context.pushClipRRect(
      needsCompositing,
      offset,
      _box,
      RRect.fromRectAndRadius(
        _box,
        const Radius.circular(AppDesign.cardRadius),
      ),
      super.paint,
    );
  }
}
