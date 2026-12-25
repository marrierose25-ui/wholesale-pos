import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// One label/value pair in the preview details card. [tone] colours the
/// value (green total, amber owed, red money out).
class HistoryDetail {
  final String label;
  final String value;
  final Color? tone;

  const HistoryDetail(this.label, this.value, {this.tone});
}

/// One tab in a preview: label + body builder.
class HistoryTab {
  final String label;
  final WidgetBuilder builder;

  const HistoryTab(this.label, this.builder);
}

/// Shared preview scaffold (mockup 02): top bar with doc number, status
/// chips, print round button and ⋮ menu; a details card laid out as a
/// 4-column key/value grid (2 columns on phone); a segmented tab control and
/// the selected tab body.
class HistoryPreviewScaffold extends StatefulWidget {
  final String title;
  final List<StatusChipData> chips;
  final VoidCallback? onPrint;
  final List<MoreMenuItem> moreItems;
  final List<HistoryDetail> details;
  final List<HistoryTab> tabs;
  final String? detailsTitle;

  /// Shown under the details, e.g. a void button.
  final Widget? below;

  const HistoryPreviewScaffold({
    super.key,
    required this.title,
    this.chips = const [],
    this.onPrint,
    this.moreItems = const [],
    required this.details,
    required this.tabs,
    this.detailsTitle,
    this.below,
  });

  @override
  State<HistoryPreviewScaffold> createState() => _HistoryPreviewScaffoldState();
}

class _HistoryPreviewScaffoldState extends State<HistoryPreviewScaffold> {
  int _selectedTab = 0;

  @override
  Widget build(BuildContext context) {
    final tabs = widget.tabs;
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: widget.title,
        chips: [for (final chip in widget.chips) StatusChip.fromData(chip)],
        actions: [
          if (widget.onPrint != null)
            RoundIconButton(
              icon: CupertinoIcons.printer,
              tooltip: 'Print',
              onTap: widget.onPrint,
            ),
          if (widget.moreItems.isNotEmpty) MoreMenu(items: widget.moreItems),
        ],
      ),
      body: AppBackground(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1100),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _DetailsCard(
                    title: widget.detailsTitle,
                    details: widget.details,
                  ),
                  if (widget.below != null) ...[
                    const SizedBox(height: 14),
                    widget.below!,
                  ],
                  if (tabs.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: AppSegmented(
                        tabs: [for (final t in tabs) t.label],
                        selectedIndex: _selectedTab,
                        onSelect: (i) => setState(() => _selectedTab = i),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Builder(
                      builder:
                          tabs[_selectedTab.clamp(0, tabs.length - 1)].builder,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DetailsCard extends StatelessWidget {
  final String? title;
  final List<HistoryDetail> details;

  const _DetailsCard({this.title, required this.details});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        border: Border.all(color: AppDesign.cardBorder),
        boxShadow: AppDesign.softCardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (title != null) ...[
            Text(
              title!,
              style: TextStyle(
                color: AppDesign.textStrong,
                fontSize: 14,
                fontWeight: FontWeight.w700,
                fontFamily: AppDesign.fontBody,
              ),
            ),
            const SizedBox(height: 14),
          ],
          LayoutBuilder(
            builder: (context, constraints) {
              final columns = constraints.maxWidth < 600 ? 2 : 4;
              const spacing = 16.0;
              final itemWidth =
                  (constraints.maxWidth - spacing * (columns - 1)) / columns;
              return Wrap(
                spacing: spacing,
                runSpacing: 14,
                children: [
                  for (final detail in details)
                    SizedBox(
                      width: itemWidth,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            detail.label,
                            style: TextStyle(
                              color: AppDesign.textMuted,
                              fontSize: 11.5,
                              fontFamily: AppDesign.fontBody,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            detail.value,
                            softWrap: true,
                            style: AppDesign.data(
                              fontSize: 13.5,
                              weight: FontWeight.w600,
                              color: detail.tone ?? AppDesign.textStrong,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

/// One line of [HistoryItemsTable].
class HistoryItemRow {
  final String name;
  final String sku;
  final String qtyText;
  final int unitPriceMinor;
  final int totalMinor;

  const HistoryItemRow({
    required this.name,
    required this.sku,
    required this.qtyText,
    required this.unitPriceMinor,
    required this.totalMinor,
  });
}

/// Items table used inside previews (mockup 02): No. | Item + SKU | Qty |
/// Unit price | Total with a green total footer. On phone (< 600 px) the
/// rows become stacked cards.
class HistoryItemsTable extends StatelessWidget {
  final List<HistoryItemRow> rows;
  final int? totalMinor;

  const HistoryItemsTable({super.key, required this.rows, this.totalMinor});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        border: Border.all(color: AppDesign.cardBorder),
        boxShadow: AppDesign.softCardShadow,
      ),
      clipBehavior: Clip.antiAlias,
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 600) {
            return _stacked(context);
          }
          return _table(context);
        },
      ),
    );
  }

  Widget _totalFooter({required bool phone}) {
    return Container(
      color: AppDesign.chipGreenFill.withValues(
        alpha: AppDesign.isDark ? 0.35 : 0.55,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          Text(
            'Total',
            style: TextStyle(
              color: AppDesign.textSecondary,
              fontSize: 13,
              fontWeight: FontWeight.w500,
              fontFamily: AppDesign.fontBody,
            ),
          ),
          const SizedBox(width: 16),
          Flexible(
            child: Text(
              totalMinor == null ? '—' : MoneyUtils.formatBr(totalMinor!),
              textAlign: TextAlign.right,
              style: AppDesign.data(
                fontSize: phone ? 15 : 17,
                weight: FontWeight.w700,
                color: AppDesign.amountGreen,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _table(BuildContext context) {
    Widget cell(String text, {bool bold = false, Color? color}) => Text(
      text,
      softWrap: true,
      style: TextStyle(
        color: color ?? AppDesign.textStrong,
        fontSize: 12.5,
        fontWeight: bold ? FontWeight.w600 : FontWeight.w400,
        fontFamily: AppDesign.fontBody,
      ),
    );

    Widget money(int minor) => Text(
      MoneyUtils.formatBr(minor),
      maxLines: 1,
      softWrap: false,
      textAlign: TextAlign.right,
      style: AppDesign.data(
        fontSize: 12.5,
        weight: FontWeight.w500,
        color: AppDesign.textStrong,
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          color: AppDesign.headerTint,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(
            children: [
              SizedBox(width: 40, child: cell('No.', bold: true)),
              Expanded(flex: 4, child: cell('Item', bold: true)),
              Expanded(
                flex: 2,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: cell('Qty', bold: true),
                ),
              ),
              Expanded(
                flex: 2,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: cell('Unit price', bold: true),
                ),
              ),
              Expanded(
                flex: 2,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: cell('Total', bold: true),
                ),
              ),
            ],
          ),
        ),
        for (var i = 0; i < rows.length; i++)
          Container(
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: AppDesign.hairline)),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(width: 40, child: cell('${i + 1}')),
                Expanded(
                  flex: 4,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      cell(rows[i].name, bold: true),
                      const SizedBox(height: 2),
                      cell(rows[i].sku, color: AppDesign.link),
                    ],
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: cell(rows[i].qtyText),
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: money(rows[i].unitPriceMinor),
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: money(rows[i].totalMinor),
                  ),
                ),
              ],
            ),
          ),
        _totalFooter(phone: false),
      ],
    );
  }

  Widget _stacked(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < rows.length; i++)
          Container(
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: AppDesign.hairline)),
            ),
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '${i + 1}. ${rows[i].name}',
                  softWrap: true,
                  style: TextStyle(
                    color: AppDesign.textStrong,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  rows[i].sku,
                  style: TextStyle(
                    color: AppDesign.link,
                    fontSize: 11.5,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 12,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      rows[i].qtyText,
                      style: TextStyle(
                        color: AppDesign.textSecondary,
                        fontSize: 12.5,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                    Text(
                      MoneyUtils.formatBr(rows[i].unitPriceMinor),
                      style: AppDesign.data(
                        fontSize: 12.5,
                        weight: FontWeight.w500,
                        color: AppDesign.textSecondary,
                      ),
                    ),
                    Text(
                      MoneyUtils.formatBr(rows[i].totalMinor),
                      style: AppDesign.data(
                        fontSize: 13,
                        weight: FontWeight.w600,
                        color: AppDesign.textStrong,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        _totalFooter(phone: true),
      ],
    );
  }
}
