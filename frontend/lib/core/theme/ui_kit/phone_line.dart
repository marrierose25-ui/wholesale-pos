import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'busy_button.dart';
import 'form_kit.dart';
import 'phone_kit.dart';

/// Unit, Qty, Unit price and Total: the same four columns in the header and
/// in every [PhoneLine].
Widget _columns(List<Widget> cells) => Row(
  children: [
    for (var i = 0; i < cells.length; i++) ...[
      if (i > 0) const SizedBox(width: 5),
      Expanded(flex: const [106, 82, 114, 118][i], child: cells[i]),
    ],
  ],
);

/// The items table of POS, faktur, purchase and edit items on a phone: the
/// tablet's table with two lines per item, and the item search as last row.
class PhoneLines extends StatelessWidget {
  /// The [PhoneLine]s.
  final List<Widget> lines;

  /// Null when the items can't be changed.
  final Widget? search;

  const PhoneLines({super.key, required this.lines, this.search});

  @override
  Widget build(BuildContext context) => KitCard(
    padding: EdgeInsets.zero,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          color: AppDesign.headerTint,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: _columns(const [
            KitHeadCell('Unit'),
            KitHeadCell('Qty', align: TextAlign.right),
            KitHeadCell('Unit price', align: TextAlign.right),
            KitHeadCell('Total', align: TextAlign.right),
          ]),
        ),
        ...lines,
        if (search != null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                _number(lines.length + 1, AppDesign.textMuted),
                Expanded(child: search!),
              ],
            ),
          )
        else if (lines.isEmpty)
          const PhoneRow('No items', plain: true),
      ],
    ),
  );
}

Widget _number(int n, Color color) => ConstrainedBox(
  constraints: const BoxConstraints(minWidth: 22),
  child: Text(
    '$n ',
    style: AppDesign.body(color: color, fontSize: 13),
  ),
);

/// One item of [PhoneLines], changed in place: number and name, then unit,
/// quantity, price and total under the column names.
class PhoneLine extends StatefulWidget {
  final int number;
  final String name;

  /// Always shown under the name (what was given, the total before).
  final String detail;

  /// Shown while the item is being changed.
  final String stock;

  /// What is missing or wrong.
  final String? warning;

  /// Red text on a line of its own, under the detail.
  final String? note;
  final Color? color;

  /// The units to pick from; set until one is picked.
  final List<KitOption<int>> choices;
  final ValueChanged<int>? onChoose;
  final Widget unit;
  final Widget qty;

  /// Null on a giveaway.
  final Widget? price;
  final String total;
  final Key? totalKey;

  /// Remove button, or the menu of a saved line.
  final Widget trailing;

  const PhoneLine({
    super.key,
    required this.number,
    required this.name,
    this.detail = '',
    this.stock = '',
    this.warning,
    this.note,
    this.color,
    this.choices = const [],
    this.onChoose,
    required this.unit,
    required this.qty,
    this.price,
    required this.total,
    this.totalKey,
    required this.trailing,
  });

  /// The boxes of an item have less room for their text than a form's.
  static double fieldPadding(BuildContext context) =>
      context.findAncestorWidgetOfExactType<PhoneLine>() == null ? 12 : 6;

  @override
  State<PhoneLine> createState() => _PhoneLineState();
}

class _PhoneLineState extends State<PhoneLine> {
  bool _active = false;

  @override
  void initState() {
    super.initState();
    if (widget.choices.isEmpty) return;
    // Nothing in the line takes the focus yet, so nothing scrolls to it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Scrollable.ensureVisible(
        context,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final line = widget;
    Widget note(String text, Color color) => Text(
      text,
      style: AppDesign.body(color: color, fontSize: 12),
    );
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (active) => setState(() => _active = active),
      child: Container(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: AppDesign.hairline)),
        ),
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: _number(line.number, AppDesign.textStrong),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 5),
                      Text(
                        line.name,
                        style: AppDesign.body(
                          color: AppDesign.textStrong,
                          fontSize: 14.5,
                          weight: FontWeight.w700,
                        ),
                      ),
                      if (line.detail.isNotEmpty)
                        note(line.detail, AppDesign.textSecondary),
                      if (line.note != null)
                        note(line.note!, AppDesign.amountRed),
                      if (_active &&
                          line.stock.isNotEmpty &&
                          line.stock != line.warning)
                        note(line.stock, AppDesign.textSecondary),
                      if (line.warning != null)
                        note(line.warning!, line.color ?? AppDesign.amountAmber),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                line.trailing,
              ],
            ),
            const SizedBox(height: 6),
            if (line.choices.isNotEmpty)
              // Part of the search field: a press must not close the keyboard.
              TextFieldTapRegion(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final o in line.choices)
                      _UnitChoice(o, onTap: () => line.onChoose?.call(o.value)),
                  ],
                ),
              )
            else
              _columns([
                line.unit,
                line.qty,
                line.price ?? const SizedBox.shrink(),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    line.total,
                    key: line.totalKey,
                    style: AppDesign.data(
                      color: AppDesign.textStrong,
                      fontSize: 14.5,
                      weight: FontWeight.w700,
                    ),
                  ),
                ),
              ]),
          ],
        ),
      ),
    );
  }
}

class _UnitChoice extends StatelessWidget {
  final KitOption<int> option;
  final VoidCallback onTap;

  const _UnitChoice(this.option, {required this.onTap});

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
      child: Container(
        constraints: const BoxConstraints(minHeight: 44),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          color: AppDesign.chipBlueFill,
          borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
          border: Border.all(color: AppDesign.blue),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              option.label,
              style: AppDesign.body(
                color: AppDesign.textStrong,
                fontSize: 13.5,
                weight: FontWeight.w700,
              ),
            ),
            if (option.sub != null)
              Text(
                option.sub!,
                style: AppDesign.body(
                  color: AppDesign.textSecondary,
                  fontSize: 12,
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

/// The bar right above the keyboard while the items of [PhoneLines] are typed.
/// A phone's number keys have no Enter, so Next item goes back to [search].
/// Otherwise shows [child], the page's own bottom bar.
class PhoneEntryBar extends StatefulWidget {
  final int count;
  final int totalMinorUnits;
  final FocusNode search;
  final Widget child;

  const PhoneEntryBar({
    super.key,
    required this.count,
    required this.totalMinorUnits,
    required this.search,
    this.child = const SizedBox.shrink(),
  });

  @override
  State<PhoneEntryBar> createState() => _PhoneEntryBarState();
}

class _PhoneEntryBarState extends State<PhoneEntryBar>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance.addListener(_refresh);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_refresh);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  bool _inItems = false;

  // Not in build: the field with the focus may be going away right then.
  void _refresh() {
    if (!mounted) return;
    final focus = FocusManager.instance.primaryFocus?.context;
    setState(
      () => _inItems =
          focus != null &&
          focus.mounted &&
          focus.findAncestorWidgetOfExactType<PhoneLines>() != null,
    );
  }

  @override
  void didChangeMetrics() => _refresh();

  @override
  Widget build(BuildContext context) {
    // The page's Scaffold takes the keyboard out of MediaQuery.
    final keyboard = View.of(context).viewInsets.bottom > 0;
    if (!_inItems || !keyboard || !isPhone(context)) return widget.child;
    final count = widget.count;
    return TextFieldTapRegion(
      child: Container(
        decoration: BoxDecoration(
          color: AppDesign.card,
          border: Border(top: BorderSide(color: AppDesign.cardBorder)),
        ),
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
        child: Row(
          children: [
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  '$count ${count == 1 ? 'item' : 'items'}\n'
                  '${formatMoney(widget.totalMinorUnits)}',
                  style: AppDesign.body(
                    color: AppDesign.textStrong,
                    fontSize: 13,
                    weight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            BusyButton(
              label: 'Done',
              style: BusyButtonStyle.outline,
              onPressed: () async =>
                  FocusManager.instance.primaryFocus?.unfocus(),
            ),
            if (!widget.search.hasFocus) ...[
              const SizedBox(width: 8),
              BusyButton(
                label: 'Next item',
                onPressed: () async => widget.search.requestFocus(),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
