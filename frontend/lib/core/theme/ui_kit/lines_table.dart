import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'form_kit.dart';
import 'phone_kit.dart';

/// One column of a [LinesTable]: either a fixed [width] or a [flex] share.
class LinesTableColumn {
  final String label;
  final double? width;
  final int flex;
  final TextAlign align;

  const LinesTableColumn(
    this.label, {
    this.width,
    this.flex = 1,
    this.align = TextAlign.left,
  });
}

/// The editor items table every Round 3 editor shares (POS cart look):
/// tinted header row, numbered rows separated by hairlines, and an optional
/// last row (usually the item search). Below [phoneBreakpoint] each row is
/// rendered by [phoneRow] instead, stacked. Without a [phoneRow] the table
/// stays a table and scrolls sideways below that width.
///
/// [cells] must return one widget per column (the "No." column is added
/// automatically in front).
class LinesTable extends StatelessWidget {
  final List<LinesTableColumn> columns;
  final int rowCount;
  final List<Widget> Function(int index) cells;
  final Widget Function(int index)? phoneRow;

  /// Opens a row; the whole row is pressable.
  final void Function(int index)? onRowTap;
  final Widget? lastRow;
  final double phoneBreakpoint;
  final String emptyText;

  /// The last row is a total: it gets no number.
  final bool totalRow;

  /// [phoneRow] brings its own padding (a [PhoneRow] or [PhoneLine]).
  final bool flushPhoneRows;

  const LinesTable({
    super.key,
    required this.columns,
    required this.rowCount,
    required this.cells,
    this.phoneRow,
    this.onRowTap,
    this.lastRow,
    this.phoneBreakpoint = 640,
    this.emptyText = '',
    this.totalRow = false,
    this.flushPhoneRows = false,
  });

  Widget _sized(LinesTableColumn c, Widget child) {
    final w = c.width;
    if (w != null) return SizedBox(width: w, child: child);
    return Expanded(flex: c.flex, child: child);
  }

  @override
  Widget build(BuildContext context) {
    return KitCard(
      padding: EdgeInsets.zero,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final phoneRow = this.phoneRow;
          if (constraints.maxWidth < phoneBreakpoint) {
            if (phoneRow == null) {
              return _SideScroll(
                child: SizedBox(width: phoneBreakpoint, child: _table()),
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (lastRow != null && isPhone(context))
                  Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12), child: lastRow),
                for (var i = 0; i < rowCount; i++)
                  Container(
                    decoration: BoxDecoration(
                      border: Border(
                        bottom: BorderSide(color: AppDesign.hairline),
                      ),
                    ),
                    padding: isPhone(context) && flushPhoneRows
                        ? null
                        : const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    child: phoneRow(i),
                  ),
                if (rowCount == 0 && emptyText.isNotEmpty) _empty(),
                if (lastRow != null && !isPhone(context))
                  Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12), child: lastRow),
              ],
            );
          }
          return _table();
        },
      ),
    );
  }

  Widget _table() {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                color: AppDesign.headerTint,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    const SizedBox(width: 34, child: KitHeadCell('No.')),
                    for (var c = 0; c < columns.length; c++) ...[
                      if (c > 0) const SizedBox(width: 8),
                      _sized(
                        columns[c],
                        KitHeadCell(columns[c].label, align: columns[c].align),
                      ),
                    ],
                  ],
                ),
              ),
              for (var i = 0; i < rowCount; i++)
                _pressable(i, Container(
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(color: AppDesign.hairline),
                    ),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 34,
                        child: totalRow && i == rowCount - 1
                            ? null
                            : _no(i + 1, strong: true),
                      ),
                      ...() {
                        final row = cells(i);
                        assert(row.length == columns.length);
                        return [
                          for (var c = 0; c < columns.length; c++) ...[
                            if (c > 0) const SizedBox(width: 8),
                            _sized(columns[c], row[c]),
                          ],
                        ];
                      }(),
                    ],
                  ),
                )),
              if (rowCount == 0 && emptyText.isNotEmpty) _empty(),
              if (lastRow != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                  child: Row(
                    children: [
                      SizedBox(width: 34, child: _no(rowCount + 1)),
                      Expanded(child: lastRow!),
                    ],
                  ),
                ),
            ],
          );
  }

  Widget _pressable(int i, Widget row) => onRowTap == null
      ? row
      : InkWell(onTap: () => onRowTap!(i), child: row);

  Widget _no(int n, {bool strong = false}) => Text(
    '$n',
    style: TextStyle(
      color: strong ? AppDesign.textStrong : AppDesign.textMuted,
      fontSize: 13,
      fontFamily: AppDesign.fontBody,
    ),
  );

  Widget _empty() => Padding(
    padding: const EdgeInsets.all(20),
    child: Text(
      emptyText,
      textAlign: TextAlign.center,
      style: TextStyle(
        color: AppDesign.textMuted,
        fontSize: 13,
        fontFamily: AppDesign.fontBody,
      ),
    ),
  );
}

/// Scrolls sideways with a bar that always shows, so it is clear that there
/// are more columns, and a mouse can drag it.
class _SideScroll extends StatefulWidget {
  final Widget child;

  const _SideScroll({required this.child});

  @override
  State<_SideScroll> createState() => _SideScrollState();
}

class _SideScrollState extends State<_SideScroll> {
  final _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scrollbar(
    controller: _controller,
    thumbVisibility: true,
    child: SingleChildScrollView(
      controller: _controller,
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.only(bottom: 10),
      child: widget.child,
    ),
  );
}

/// Item cell: bold name, muted line under it (stock, SKU…).
class LineItemCell extends StatelessWidget {
  final String name;
  final String? sub;
  final Color? subColor;

  const LineItemCell(this.name, {super.key, this.sub, this.subColor});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          name,
          softWrap: true,
          style: TextStyle(
            color: AppDesign.textStrong,
            fontSize: 13.5,
            fontWeight: FontWeight.w700,
            fontFamily: AppDesign.fontBody,
          ),
        ),
        if (sub != null && sub!.isNotEmpty)
          Text(
            sub!,
            softWrap: true,
            style: TextStyle(
              color: subColor ?? AppDesign.textMuted,
              fontSize: 11.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
      ],
    );
  }
}

/// Right-aligned money / number cell.
class LineAmountCell extends StatelessWidget {
  final String text;
  final bool bold;
  final Color? color;

  const LineAmountCell(this.text, {super.key, this.bold = true, this.color});

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      textAlign: TextAlign.right,
      style: AppDesign.data(
        fontSize: 13.5,
        weight: bold ? FontWeight.w700 : FontWeight.w500,
        color: color ?? AppDesign.textStrong,
      ),
    );
  }
}

/// Plain muted text cell.
class LineTextCell extends StatelessWidget {
  final String text;
  final TextAlign align;

  const LineTextCell(this.text, {super.key, this.align = TextAlign.left});

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      textAlign: align,
      softWrap: true,
      style: TextStyle(
        color: AppDesign.textSecondary,
        fontSize: 13,
        fontFamily: AppDesign.fontBody,
      ),
    );
  }
}
