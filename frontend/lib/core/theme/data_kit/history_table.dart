import 'package:material_ui/material_ui.dart';

import '../../printing/print_actions.dart';
import '../../printing/print_document.dart';
import '../../printing/print_table.dart';
import '../app_design.dart';

class HistoryTableRow {
  final List<String> cells;
  final VoidCallback? onTap;

  /// Optional row action (for example a popup menu) shown after the cells.
  final Widget? trailing;

  const HistoryTableRow(this.cells, {this.onTap, this.trailing});
}

/// Shared history record table: tinted header row, compact rows with light
/// alternating shading and thin dividers, horizontally scrollable on narrow
/// screens and never truncated.
class HistoryTable extends StatelessWidget {
  final List<String> columns;
  final List<HistoryTableRow> rows;
  final double columnWidth;

  /// Optional per-column widths. Missing entries fall back to [columnWidth].
  final List<double>? columnWidths;

  /// Title used when this table is printed.
  final String printTitle;

  const HistoryTable({
    super.key,
    required this.columns,
    required this.rows,
    this.columnWidth = 110,
    this.columnWidths,
    this.printTitle = 'History',
  });

  double _widthFor(int index) => columnWidths != null && index < columnWidths!.length
      ? columnWidths![index]
      : columnWidth;

  @override
  Widget build(BuildContext context) {
    final hasTrailing = rows.any((row) => row.trailing != null);
    final trailingWidth = hasTrailing ? 44.0 : 0.0;
    final totalWidth =
        [for (var i = 0; i < columns.length; i++) _widthFor(i)].fold<double>(
          0,
          (sum, width) => sum + width,
        ) +
        trailingWidth +
        // Room for the header's PrintActions button.
        48;

    Widget buildCells(List<String> cells, {bool header = false}) => Row(
      children: [
        for (var i = 0; i < columns.length; i++)
          SizedBox(
            width: _widthFor(i),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
              child: Text(
                i < cells.length ? cells[i] : '',
                style: TextStyle(
                  color: header ? AppDesign.textHi : AppDesign.textHi,
                  fontSize: header ? 11 : 12,
                  fontWeight: header ? FontWeight.w700 : FontWeight.w400,
                ),
              ),
            ),
          ),
      ],
    );

    final header = Container(
      decoration: BoxDecoration(
        color: AppDesign.panel,
        border: Border(bottom: BorderSide(color: AppDesign.stroke)),
      ),
      child: Row(
        children: [
          buildCells(columns, header: true),
          PrintActions(
            tooltip: 'Print',
            fileName: printFileName(printTitle, 'table'),
            buildDocument: () async => buildTablePrint(
              title: printTitle,
              header: await loadPrintHeader(),
              headers: columns,
              rows: [for (final row in rows) row.cells],
            ),
          ),
        ],
      ),
    );

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: SizedBox(
        width: totalWidth,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            header,
            for (var i = 0; i < rows.length; i++)
              Material(
                color: i.isEven ? AppDesign.card : AppDesign.cardSoft,
                child: InkWell(
                  onTap: rows[i].onTap,
                  child: Container(
                    decoration: BoxDecoration(
                      border: Border(
                        bottom: BorderSide(color: AppDesign.stroke),
                      ),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        buildCells(rows[i].cells),
                        if (hasTrailing)
                          SizedBox(
                            width: trailingWidth,
                            child: rows[i].trailing ?? const SizedBox.shrink(),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
