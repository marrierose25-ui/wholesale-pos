import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'empty_state.dart';
import 'typography.dart';

/// One row of a [DataList]: a primary line with an optional muted secondary
/// line (e.g. item name over SKU) and 1–3 right-aligned numeric values.
class DataListRow {
  final String primary;
  final String? secondary;
  final List<String> values;
  final VoidCallback? onTap;

  const DataListRow({
    required this.primary,
    this.secondary,
    required this.values,
    this.onTap,
  });
}

/// Tabular list for data screens (Task 3.1).
///
/// The header row stays pinned above the scrollable rows (hairline dividers
/// between rows), rows are built lazily with `ListView.builder`, and tapping a
/// row calls its [DataListRow.onTap]. Place it in a bounded box (for example
/// `Expanded` or a `SizedBox` with height) for its own scrolling, or pass
/// [shrinkWrap] to embed it inside a page scroll view.
class DataList extends StatelessWidget {
  final List<String> columns;
  final List<DataListRow> rows;
  final String emptyText;
  final bool shrinkWrap;
  final EdgeInsetsGeometry padding;

  const DataList({
    super.key,
    required this.columns,
    required this.rows,
    this.emptyText = 'Nothing to show',
    this.shrinkWrap = false,
    this.padding = const EdgeInsets.symmetric(horizontal: 14),
  }) : assert(
         columns.length >= 1 && columns.length <= 3,
         'DataList supports 1–3 numeric columns',
       );

  static const int _primaryFlex = 3;
  static const int _columnFlex = 2;

  @override
  Widget build(BuildContext context) {
    assert(
      rows.every((row) => row.values.length == columns.length),
      'Every DataListRow needs one value per column',
    );
    final header = Container(
      padding: padding,
      decoration: BoxDecoration(
        color: AppDesign.card,
        border: Border(bottom: BorderSide(color: AppDesign.stroke)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            const Expanded(flex: _primaryFlex, child: SizedBox.shrink()),
            for (final column in columns)
              Expanded(
                flex: _columnFlex,
                child: Text(
                  column,
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: DataTypography.tableHeader,
                ),
              ),
          ],
        ),
      ),
    );

    if (rows.isEmpty) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          header,
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 18),
            child: EmptyState(emptyText),
          ),
        ],
      );
    }

    final list = ListView.builder(
      shrinkWrap: shrinkWrap,
      physics: shrinkWrap ? const NeverScrollableScrollPhysics() : null,
      padding: EdgeInsets.zero,
      itemCount: rows.length,
      itemBuilder: (context, index) => DataListRowTile(
        row: rows[index],
        padding: padding,
        primaryFlex: _primaryFlex,
        columnFlex: _columnFlex,
      ),
    );

    return Column(
      mainAxisSize: shrinkWrap ? MainAxisSize.min : MainAxisSize.max,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        if (shrinkWrap) list else Expanded(child: list),
      ],
    );
  }
}

/// One tabular row (primary + muted secondary line, right-aligned values,
/// hairline divider) shared by [DataList] and by day-grouped sliver lists.
class DataListRowTile extends StatelessWidget {
  final DataListRow row;
  final EdgeInsetsGeometry padding;
  final int primaryFlex;
  final int columnFlex;

  const DataListRowTile({
    super.key,
    required this.row,
    this.padding = const EdgeInsets.symmetric(horizontal: 14),
    this.primaryFlex = 3,
    this.columnFlex = 2,
  });

  @override
  Widget build(BuildContext context) {
    final content = Container(
      padding: padding,
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AppDesign.stroke)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          children: [
            Expanded(
              flex: primaryFlex,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    row.primary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: DataTypography.rowPrimary,
                  ),
                  if (row.secondary != null)
                    Text(
                      row.secondary!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: DataTypography.rowSecondary,
                    ),
                ],
              ),
            ),
            for (final value in row.values)
              Expanded(
                flex: columnFlex,
                child: Text(
                  value,
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: DataTypography.dataCell,
                ),
              ),
          ],
        ),
      ),
    );
    if (row.onTap == null) return content;
    return Material(
      color: Colors.transparent,
      child: InkWell(onTap: row.onTap, child: content),
    );
  }
}
