import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import '../../utils/date_formatter.dart';
import '../app_design.dart';
import 'busy_button.dart';
import 'phone_band.dart';
import 'phone_kit.dart';
import 'phone_line.dart';
import 'status_chip.dart';

/// form kit: the card, field, stepper, select and summary rows every
/// editor screen (POS, bulk order, purchase, stock ops, edit sale) shares.

/// "37,000.00" — money without the currency (U8: "Br" only on big totals).
String formatMoney(int minorUnits) {
  final withBr = MoneyUtils.formatBr(minorUnits);
  return withBr.endsWith(' Br')
      ? withBr.substring(0, withBr.length - 3)
      : withBr;
}

/// "20 kuntal" / "2.5 kg": a billed quantity with its unit.
String formatQty(int milliunits, String unit) {
  final qty = MoneyUtils.milliunitsToString(milliunits);
  return unit.isEmpty ? qty : '$qty $unit';
}

/// White card with the shared hairline border and soft shadow.
class KitCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? borderColor;
  final Color? color;

  const KitCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(18),
    this.borderColor,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    if (isPhone(context)) {
      return PhoneBand(
        color: color,
        borderColor: borderColor,
        child: Padding(padding: padding, child: child),
      );
    }
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: color ?? AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        border: Border.all(color: borderColor ?? AppDesign.cardBorder),
        boxShadow: AppDesign.softCardShadow,
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}

/// Card title ("How is it paid?").
class KitCardTitle extends StatelessWidget {
  final String text;
  final Widget? trailing;

  const KitCardTitle(this.text, {super.key, this.trailing});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              color: AppDesign.textStrong,
              fontSize: 14.5,
              fontWeight: FontWeight.w700,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        ),
        ?trailing,
      ],
    );
  }
}

/// Small grey label above a field.
class KitLabel extends StatelessWidget {
  final String text;

  const KitLabel(this.text, {super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Text(
        text,
        style: TextStyle(
          color: AppDesign.textSecondary,
          fontSize: 12,
          fontWeight: FontWeight.w500,
          fontFamily: AppDesign.fontBody,
        ),
      ),
    );
  }
}

/// The shared input: grey fill, 1 px border, 10 px radius. [highlight]
/// paints the amber "changed" border used by Edit items.
class KitTextField extends StatelessWidget {
  final TextEditingController controller;
  final String? hint;
  final bool numeric;
  final bool alignRight;
  final bool enabled;
  final bool highlight;

  /// A blue box that stands out from the fields around it.
  final bool bright;
  final bool readOnly;
  final bool bold;
  final FocusNode? focusNode;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final double height;
  final int maxLines;
  final Key? fieldKey;
  final bool autofocus;
  final bool obscureText;
  final Widget? suffix;

  const KitTextField({
    super.key,
    required this.controller,
    this.hint,
    this.numeric = false,
    this.alignRight = false,
    this.enabled = true,
    this.highlight = false,
    this.bright = false,
    this.readOnly = false,
    this.bold = false,
    this.focusNode,
    this.onChanged,
    this.onSubmitted,
    this.height = 42,
    this.maxLines = 1,
    this.fieldKey,
    this.autofocus = false,
    this.obscureText = false,
    this.suffix,
  });

  @override
  Widget build(BuildContext context) {
    final padding = PhoneLine.fieldPadding(context);
    final style = AppDesign.data(
      fontSize: 14,
      weight: bold || bright ? FontWeight.w700 : FontWeight.w500,
      color: AppDesign.textStrong,
    );
    if (padding == 12) return _field(padding, style);
    // A long price in a small phone's item line gets smaller instead of cut.
    final tight = style.copyWith(letterSpacing: 0);
    return LayoutBuilder(
      builder: (context, box) => ValueListenableBuilder(
        valueListenable: controller,
        builder: (context, value, _) {
          final text = TextPainter(
            text: TextSpan(text: value.text, style: tight),
            textDirection: TextDirection.ltr,
            textScaler: MediaQuery.textScalerOf(context),
          )..layout();
          // The cursor needs a few pixels too.
          final fit = (box.maxWidth - 2 * padding - 5) / text.width;
          text.dispose();
          return _field(
            padding,
            fit < 1 ? tight.copyWith(fontSize: 14 * fit.clamp(0.6, 1)) : tight,
          );
        },
      ),
    );
  }

  Widget _field(double padding, TextStyle style) {
    final borderColor = highlight
        ? AppDesign.amountAmber
        : bright
        ? AppDesign.accent
        : AppDesign.fieldBorder;
    OutlineInputBorder border(Color color, [double width = 1]) =>
        OutlineInputBorder(
          gapPadding: padding == 12 ? 4 : 0,
          borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
          borderSide: BorderSide(color: color, width: width),
        );
    return SizedBox(
      height: maxLines == 1 ? height : null,
      child: TextField(
        key: fieldKey,
        controller: controller,
        focusNode: focusNode,
        enabled: enabled,
        readOnly: readOnly,
        autofocus: autofocus,
        obscureText: obscureText,
        maxLines: maxLines,
        textAlign: alignRight ? TextAlign.right : TextAlign.start,
        // In an item line a new number replaces the old one.
        selectAllOnFocus: padding < 12 ? true : null,
        keyboardType: numeric
            ? const TextInputType.numberWithOptions(decimal: true)
            : TextInputType.text,
        inputFormatters: numeric
            ? [FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]'))]
            : null,
        onChanged: onChanged,
        onSubmitted: onSubmitted,
        style: style,
        decoration: InputDecoration(
          // Windows would draw the box 8 px lower than its neighbours.
          visualDensity: VisualDensity.standard,
          isDense: true,
          hintText: hint,
          suffixIcon: suffix,
          hintStyle: TextStyle(
            color: bright ? AppDesign.chipBlueText : AppDesign.textMuted,
            fontSize: 13.5,
            fontFamily: AppDesign.fontBody,
          ),
          filled: true,
          fillColor: bright
              ? AppDesign.chipBlueFill
              : readOnly || !enabled
              ? AppDesign.headerTint
              : AppDesign.fieldFill,
          contentPadding: EdgeInsets.symmetric(
            horizontal: padding,
            vertical: 11,
          ),
          enabledBorder: border(borderColor, highlight || bright ? 1.5 : 1),
          disabledBorder: border(bright ? AppDesign.accent : AppDesign.fieldBorder),
          focusedBorder: border(AppDesign.blue, 1.5),
          border: border(borderColor),
        ),
      ),
    );
  }
}

/// Something is typed but it is not a quantity, like "1.2345". A page must say
/// so and wait: counting it as 0 would leave that line out without a word.
bool quantityUnreadable(TextEditingController box) =>
    box.text.trim().isNotEmpty &&
    MoneyUtils.stringToMilliunits(box.text.trim()) == null;

/// The same for a box with money.
bool moneyUnreadable(TextEditingController box) =>
    box.text.trim().isNotEmpty &&
    MoneyUtils.stringToMinorUnits(box.text.trim()) == null;

const quantityHelp = 'Type the quantities like 2 or 2.5, with at most 3 '
    'numbers after the point.';
const moneyHelp = 'Enter amounts like 1500 or 1500.50.';

/// −/+ quantity stepper around a numeric field. Values are milliunits;
/// [step] is one whole unit (1000) by default. Typing is allowed and
/// clamped on every change to [min]..[max].
class QtyStepper extends StatefulWidget {
  final TextEditingController controller;
  final int min;
  final int max;
  final int step;
  final ValueChanged<int> onChanged;
  final double fieldWidth;
  final Key? fieldKey;
  final String? hint;
  final bool autofocus;

  const QtyStepper({
    super.key,
    required this.controller,
    required this.onChanged,
    this.min = 0,
    // Not `1 << 40`: a browser shifts 32 bits, so that is 0 there.
    this.max = 1000000000000,
    this.step = 1000,
    this.fieldWidth = 74,
    this.fieldKey,
    this.hint,
    this.autofocus = false,
  });

  @override
  State<QtyStepper> createState() => _QtyStepperState();
}

class _QtyStepperState extends State<QtyStepper> {
  late final FocusNode _focusNode = FocusNode()..addListener(_onFocus);

  @override
  void initState() {
    super.initState();
    if (widget.autofocus) _focusNode.requestFocus();
  }

  int get min => widget.min;
  int get max => widget.max;
  int get step => widget.step;
  TextEditingController get controller => widget.controller;

  void _onFocus() {
    if (!mounted) return;
    if (!_focusNode.hasFocus) return;
    try {
      final text = controller.text;
      controller.selection = TextSelection(
        baseOffset: 0,
        extentOffset: text.length,
      );
    } catch (_) {
      // Controller may already be disposed (e.g. row removed); ignore.
    }
  }

  @override
  void dispose() {
    _focusNode
      ..removeListener(_onFocus)
      ..dispose();
    super.dispose();
  }

  int get _value =>
      MoneyUtils.stringToMilliunits(controller.text.trim()) ?? min;

  void _set(int value) {
    final clamped = value.clamp(min, max < min ? min : max);
    final text = MoneyUtils.milliunitsToString(clamped);
    // Without a caret a browser selects the whole box.
    controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    widget.onChanged(clamped);
  }

  @override
  Widget build(BuildContext context) {
    Widget round(IconData icon, String tip, VoidCallback? onTap) => Semantics(
      button: true,
      label: tip,
      child: InkResponse(
        onTap: onTap,
        radius: 22,
        child: Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: AppDesign.card,
            shape: BoxShape.circle,
            border: Border.all(color: AppDesign.fieldBorder),
          ),
          child: Icon(
            icon,
            size: 15,
            color: onTap == null ? AppDesign.textMuted : AppDesign.textStrong,
          ),
        ),
      ),
    );
    final value = _value;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        round(
          CupertinoIcons.minus,
          'Less',
          value <= min ? null : () => _set(value - step),
        ),
        const SizedBox(width: 8),
        SizedBox(
          width: widget.fieldWidth,
          child: KitTextField(
            fieldKey: widget.fieldKey,
            controller: controller,
            focusNode: _focusNode,
            hint: widget.hint,
            numeric: true,
            highlight: quantityUnreadable(controller),
            bold: true,
            alignRight: false,
            onChanged: (text) {
              var current = text;
              if (RegExp(r'^0+\d').hasMatch(current)) {
                current = current.replaceFirst(RegExp(r'^0+'), '');
                if (current.isEmpty) current = '0';
                controller.value = TextEditingValue(
                  text: current,
                  selection: TextSelection.collapsed(offset: current.length),
                );
              }
              final parsed = MoneyUtils.stringToMilliunits(current.trim());
              // An emptied box is no quantity: the page must not go on with
              // the number that stood there.
              if (parsed == null) {
                widget.onChanged(min);
                return;
              }
              if (parsed > max || parsed < min) {
                _set(parsed);
                return;
              }
              widget.onChanged(parsed);
            },
          ),
        ),
        const SizedBox(width: 8),
        round(
          CupertinoIcons.plus,
          'More',
          value >= max ? null : () => _set(value + step),
        ),
      ],
    );
  }
}

/// One choice in a [KitSelect].
class KitOption<T> {
  final T value;
  final String label;
  final String? sub;

  const KitOption(this.value, this.label, {this.sub});
}

/// Select box that looks like a field (label + chevron) and opens a menu.
class KitSelect<T> extends StatelessWidget {
  final T? value;
  final List<KitOption<T>> options;
  final ValueChanged<T>? onChanged;
  final String hint;
  final double height;

  /// Cuts a long choice in the box with "…"; the menu shows all of it.
  final int? maxLines;

  const KitSelect({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
    this.hint = 'Choose',
    this.height = 42,
    this.maxLines,
  });

  @override
  Widget build(BuildContext context) {
    KitOption<T>? selected;
    for (final o in options) {
      if (o.value == value) selected = o;
    }
    final enabled = onChanged != null && options.isNotEmpty;
    // As wide as the box and right under it; PopupMenuButton is only as wide
    // as its longest line.
    Future<void> open(BuildContext boxContext) async {
      final box = boxContext.findRenderObject()! as RenderBox;
      final overlay =
          Navigator.of(boxContext).overlay!.context.findRenderObject()!
              as RenderBox;
      final at = box.localToGlobal(Offset.zero, ancestor: overlay);
      final width = box.size.width;
      final picked = await showMenu<T>(
        context: boxContext,
        constraints: BoxConstraints(
          minWidth: width,
          maxWidth: width < 280 ? 280 : width,
        ),
        position: RelativeRect.fromRect(
          (at + Offset(0, box.size.height + 4)) & Size(width, 0),
          Offset.zero & overlay.size,
        ),
      color: AppDesign.card,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: AppDesign.cardBorder),
      ),
        items: [
        for (final o in options)
          PopupMenuItem<T>(
            value: o.value,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  o.label,
                  style: TextStyle(
                    color: AppDesign.textStrong,
                    fontSize: 13.5,
                    fontWeight: o.value == value
                        ? FontWeight.w700
                        : FontWeight.w500,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
                if (o.sub != null)
                  Text(
                    o.sub!,
                    style: TextStyle(
                      color: AppDesign.textMuted,
                      fontSize: 11.5,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
              ],
            ),
          ),
        ],
      );
      if (picked != null && boxContext.mounted) onChanged?.call(picked);
    }

    return Semantics(
      button: true,
      enabled: enabled,
      child: Builder(builder: (boxContext) => InkWell(
      onTap: enabled ? () => open(boxContext) : null,
      borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
      child: Container(
        height: height,
        padding: EdgeInsets.symmetric(
          horizontal: PhoneLine.fieldPadding(context),
        ),
        decoration: BoxDecoration(
          color: enabled ? AppDesign.fieldFill : AppDesign.headerTint,
          borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
          border: Border.all(color: AppDesign.fieldBorder),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                selected?.label ?? hint,
                softWrap: true,
                maxLines: maxLines,
                overflow: maxLines == null ? null : TextOverflow.ellipsis,
                style: TextStyle(
                  color: selected == null
                      ? AppDesign.textMuted
                      : AppDesign.textStrong,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w500,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
            ),
            if (enabled)
              Icon(
                CupertinoIcons.chevron_down,
                size: 13,
                color: AppDesign.textMuted,
              ),
          ],
        ),
      ),
    )));
  }
}

enum SummaryTone { normal, green, amber, red, muted }

/// "Items total ........ 37,000.00" row of a right-hand summary card.
class SummaryRow extends StatelessWidget {
  final String label;
  final String value;
  final SummaryTone tone;
  final bool big;
  final bool bold;

  const SummaryRow(
    this.label,
    this.value, {
    super.key,
    this.tone = SummaryTone.normal,
    this.big = false,
    this.bold = false,
  });

  @override
  Widget build(BuildContext context) {
    final color = switch (tone) {
      SummaryTone.normal => AppDesign.textStrong,
      SummaryTone.green => AppDesign.amountGreen,
      SummaryTone.amber => AppDesign.amountAmber,
      SummaryTone.red => AppDesign.amountRed,
      SummaryTone.muted => AppDesign.textMuted,
    };
    return Padding(
      padding: EdgeInsets.symmetric(vertical: big ? 6 : 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Text(
              label,
              softWrap: true,
              style: TextStyle(
                color: big || bold
                    ? AppDesign.textStrong
                    : AppDesign.textSecondary,
                fontSize: big ? 14 : 13,
                fontWeight: big || bold ? FontWeight.w700 : FontWeight.w400,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Flexible(
            child: Align(
              alignment: Alignment.centerRight,
              heightFactor: 1,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  value,
                  softWrap: false,
                  maxLines: 1,
                  style: AppDesign.data(
                    fontSize: big ? 24 : 13.5,
                    weight: big || bold ? FontWeight.w700 : FontWeight.w600,
                    color: color,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Hairline divider used inside cards.
class KitDivider extends StatelessWidget {
  final double vertical;

  const KitDivider({super.key, this.vertical = 8});

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.symmetric(vertical: vertical),
    child: Divider(height: 1, thickness: 1, color: AppDesign.hairline),
  );
}

/// Grey header row text for editor tables.
class KitHeadCell extends StatelessWidget {
  final String text;
  final TextAlign align;

  const KitHeadCell(this.text, {super.key, this.align = TextAlign.start});

  @override
  Widget build(BuildContext context) => Text(
    text,
    textAlign: align,
    style: TextStyle(
      color: AppDesign.textSecondary,
      fontSize: 12,
      fontWeight: FontWeight.w600,
      fontFamily: AppDesign.fontBody,
    ),
  );
}

/// Small round × button used to remove a table row.
class RemoveRowButton extends StatelessWidget {
  final VoidCallback? onTap;
  final String tooltip;

  const RemoveRowButton({super.key, this.onTap, this.tooltip = 'Remove'});

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: tooltip,
    child: InkResponse(
      onTap: onTap,
      radius: 18,
      child: Container(
        width: 30,
        height: 30,
        decoration: BoxDecoration(
          color: AppDesign.headerTint,
          shape: BoxShape.circle,
        ),
        child: Icon(
          CupertinoIcons.xmark,
          size: 13,
          color: AppDesign.textStrong,
        ),
      ),
    ),
  );
}

/// Asks a yes/no question in the shared dialog style. Resolves true only
/// on the confirm button (a dismiss counts as no).
Future<bool> confirmAction(
  BuildContext context, {
  required String title,
  String? message,
  required String confirmLabel,
  bool danger = false,
}) async {
  final result = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      scrollable: true,
      backgroundColor: AppDesign.card,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
      ),
      title: Text(
        title,
        style: TextStyle(
          color: AppDesign.textStrong,
          fontSize: 17,
          fontWeight: FontWeight.w700,
          fontFamily: AppDesign.fontBody,
        ),
      ),
      content: message == null
          ? null
          : Text(
              message,
              style: TextStyle(
                color: AppDesign.textSecondary,
                fontSize: 13.5,
                fontFamily: AppDesign.fontBody,
              ),
            ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: danger ? AppDesign.amountRed : AppDesign.primary,
          ),
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  return result == true;
}

/// Read-only or tappable pill for the top bar ("📅 17 Dec 2026", "Today").
class TopBarPill extends StatelessWidget {
  final IconData? icon;
  final String label;
  final VoidCallback? onTap;

  const TopBarPill({super.key, this.icon, required this.label, this.onTap});

  @override
  Widget build(BuildContext context) {
    // The same button, moved from the header to the bottom of a phone page.
    if (context.findAncestorWidgetOfExactType<PhoneActionBar>() != null) {
      return BusyButton(
        label: label,
        icon: icon,
        big: true,
        onPressed: onTap == null ? null : () async => onTap!(),
      );
    }
    return Semantics(
      button: onTap != null,
      label: label,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppDesign.pillRadius),
        child: Container(
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: AppDesign.card,
            borderRadius: BorderRadius.circular(AppDesign.pillRadius),
            border: Border.all(color: AppDesign.fieldBorder),
            boxShadow: AppDesign.pillShadow,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 15, color: AppDesign.blue),
                const SizedBox(width: 8),
              ],
              Text(
                label,
                style: TextStyle(
                  color: AppDesign.textStrong,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// "17 Dec 2026".
String formatDayShort(DateTime day) => formatDayShortCore(day);

/// Two-pane editor layout: the main column on the left and the
/// summary panel (totals + main buttons) on the right at ≥ 900 px; below
/// that the panel stacks under the content, and on phones (< 600 px) the
/// [bottomBar] replaces it (U10).
class EditorLayout extends StatelessWidget {
  final List<Widget> main;
  final List<Widget> side;
  final Widget? bottomBar;

  /// Phone with a [bottomBar]: the parts of [side] still needed there.
  final List<Widget> phoneSide;
  final double sideWidth;

  const EditorLayout({
    super.key,
    required this.main,
    required this.side,
    this.bottomBar,
    this.phoneSide = const [],
    this.sideWidth = 320,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final phone = width < 600;
        final wide = width >= 900;
        final pad = phone ? 12.0 : 24.0;
        List<Widget> spaced(List<Widget> items) => [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) const SizedBox(height: 14),
            items[i],
          ],
        ];
        if (wide) {
          return SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(pad, 20, pad, 28),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: spaced(main),
                  ),
                ),
                const SizedBox(width: 20),
                SizedBox(
                  width: sideWidth,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: spaced(side),
                  ),
                ),
              ],
            ),
          );
        }
        final scroll = SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(pad, 14, pad, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: spaced([
              ...main,
              if (!phone || bottomBar == null) ...side else ...phoneSide,
            ]),
          ),
        );
        if (!phone || bottomBar == null) return scroll;
        return Column(
          children: [
            Expanded(child: scroll),
            bottomBar!,
          ],
        );
      },
    );
  }
}

/// Phone bottom bar: a left caption/value and the main button (U10).
class EditorBottomBar extends StatelessWidget {
  final String caption;
  final String value;
  final Widget button;

  const EditorBottomBar({
    super.key,
    required this.caption,
    required this.value,
    required this.button,
  });

  @override
  Widget build(BuildContext context) => PhoneActionBar(
    [button],
    summary: Row(
      children: [
        Expanded(
          child: Text(
            caption,
            style: AppDesign.body(
              color: AppDesign.textSecondary,
              fontSize: 13,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerRight,
            child: Text(
              value,
              style: AppDesign.data(
                fontSize: 20,
                weight: FontWeight.w700,
                color: AppDesign.textStrong,
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

/// Closes the window or page of [context] after a save. It may be closing
/// already (Cancel was pressed meanwhile): another pop would then take away the
/// page under it, and leave a blank screen.
void closeOnce(BuildContext context, [Object? result]) {
  if (ModalRoute.of(context)?.isActive == false) return;
  Navigator.of(context).pop(result);
}

/// Shared dialog chrome for every round-3 dialog: title (+ badge), body,
/// hairline, right-aligned buttons.
class KitDialog extends StatelessWidget {
  final double maxWidth;
  final String title;
  final Widget? badge;
  final List<Widget> body;
  final List<Widget> actions;

  const KitDialog({
    super.key,
    required this.title,
    this.badge,
    this.maxWidth = 400,
    required this.body,
    required this.actions,
  });

  /// Phone: a sheet from the bottom, its buttons as wide as the sheet.
  Widget _sheet(BuildContext context) => Padding(
    padding: EdgeInsets.only(
      top: MediaQuery.paddingOf(context).top + 24,
      bottom: MediaQuery.viewInsetsOf(context).bottom,
    ),
    child: Align(
      alignment: Alignment.bottomCenter,
      child: CustomPaint(
        // showDialog keeps the sheet above the home bar; its colour goes on
        // to the edge of the screen.
        painter: _HomeBarStrip(
          MediaQuery.paddingOf(
            Navigator.of(context, rootNavigator: true).context,
          ).bottom,
          AppDesign.card,
        ),
        child: Material(
        color: AppDesign.card,
        clipBehavior: Clip.antiAlias,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(top: 10, bottom: 6),
                decoration: BoxDecoration(
                  color: AppDesign.fieldBorder,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 8, 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontSize: 20,
                        fontWeight: FontWeight.w700,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ),
                  ?badge,
                  IconButton(
                    tooltip: 'Close this',
                    icon: Icon(
                      Icons.close,
                      size: 22,
                      color: AppDesign.textStrong,
                    ),
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                ],
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: body,
                ),
              ),
            ),
            if (actions.length == 2)
              PhoneActionBar(actions)
            else
              Container(
                padding: EdgeInsets.fromLTRB(
                  16,
                  10,
                  16,
                  10 + MediaQuery.paddingOf(context).bottom,
                ),
                child: actions.length == 1
                    ? actions.single
                    : Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 10,
                        runSpacing: 8,
                        children: actions,
                      ),
              ),
          ],
        ),
      ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    if (isPhone(context)) return _sheet(context);
    return Dialog(
      backgroundColor: AppDesign.card,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            style: TextStyle(
                              color: AppDesign.textStrong,
                              fontSize: 17,
                              fontWeight: FontWeight.w700,
                              fontFamily: AppDesign.fontBody,
                            ),
                          ),
                        ),
                        ?badge,
                        if (actions.isEmpty)
                          IconButton(
                            tooltip: 'Close this',
                            icon: Icon(
                              Icons.close,
                              size: 22,
                              color: AppDesign.textStrong,
                            ),
                            onPressed: () => Navigator.of(context).maybePop(),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    ...body,
                  ],
                ),
              ),
            ),
            if (actions.isNotEmpty) Divider(height: 1, color: AppDesign.hairline),
            if (actions.isNotEmpty) Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              // Narrow phones: let the action buttons wrap instead of
              // overflowing the dialog.
              child: Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 10,
                runSpacing: 8,
                children: [
                  for (var i = 0; i < actions.length; i++) ...[
                    if (i > 0) const SizedBox(width: 10),
                    actions[i],
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HomeBarStrip extends CustomPainter {
  final double height;
  final Color color;
  const _HomeBarStrip(this.height, this.color);

  @override
  void paint(Canvas canvas, Size size) => canvas.drawRect(
    Rect.fromLTWH(0, size.height - 1, size.width, height + 1),
    Paint()..color = color,
  );

  @override
  bool shouldRepaint(_HomeBarStrip old) =>
      old.height != height || old.color != color;
}

/// White KPI tile with a coloured letter badge, label, big value and an
/// optional caption.
class KpiLetterTile extends StatelessWidget {
  final String letter;
  final String label;
  final String value;
  final String? caption;
  final StatusTone tone;
  final Color? valueColor;

  const KpiLetterTile({
    super.key,
    required this.letter,
    required this.label,
    required this.value,
    this.caption,
    this.tone = StatusTone.blue,
    this.valueColor,
  });

  @override
  Widget build(BuildContext context) {
    if (isPhone(context)) {
      return PhoneRow(
        label,
        plain: true,
        value: value,
        sub: caption,
        valueColor: valueColor,
      );
    }
    final (fill, text) = StatusChip.colorsFor(tone);
    return Container(
      constraints: const BoxConstraints(minHeight: 112),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        border: Border.all(color: AppDesign.cardBorder),
        boxShadow: AppDesign.softCardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 26,
                height: 26,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: fill,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  letter,
                  style: TextStyle(
                    color: text,
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    color: AppDesign.textSecondary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // Long amounts and large system text must shrink, not overflow a
          // narrow two-column phone grid.
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              style: AppDesign.data(
                fontSize: 20,
                weight: FontWeight.w700,
                color: valueColor ?? AppDesign.textStrong,
              ),
            ),
          ),
          if (caption != null) ...[
            const SizedBox(height: 3),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                caption!,
                style: TextStyle(
                  color: AppDesign.textMuted,
                  fontSize: 11.5,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
