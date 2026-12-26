import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import '../theme/ui_kit/status_chip.dart';

/// How the total on a [HistoryCard] is coloured.
enum HistoryTotalTone { green, amber, red, greyStruck }

/// One item line shown inside a history card.
class HistoryLine {
  final String label;
  final String qtyText;
  final int? amountMinor;

  /// Shown in place of the amount ("Waiting", "Given").
  final StatusChipData? status;

  const HistoryLine({
    required this.label,
    required this.qtyText,
    this.amountMinor,
    this.status,
  });
}

/// Pure data for one history entry (sale, bulk order, pickup, shift…).
class HistoryEntry {
  final String id;
  final String partyName;

  /// Strikes [partyName] through (a voided purchase).
  final bool partyStruck;
  final String partyInitial;
  final String partySub;
  final String docNo;
  final DateTime time;
  final List<HistoryLine> lines;

  /// What of this faktur went to ቀሪ እቃ. All of it is shown.
  final List<HistoryLine> restLines;

  /// How many [lines] the card shows before "+n more".
  final int maxLines;
  final List<StatusChipData> chips;
  final int? totalMinor;
  final HistoryTotalTone totalTone;

  /// Red line under the footer (e.g. "Voided by owner: wrong item").
  final String? voidNote;


  /// Lower-cased party + phone + docNo + items for local search.
  final String searchText;

  /// Keys matched by the filter pills.
  final Set<String> filterKeys;

  /// Addis calendar day used for grouping.
  final DateTime day;

  /// Optional progress bar under the lines (bulk orders "2 of 3 taken").
  final double? progress;
  final String? progressLabel;

  const HistoryEntry({
    required this.id,
    required this.partyName,
    this.partyStruck = false,
    required this.partyInitial,
    required this.partySub,
    required this.docNo,
    required this.time,
    this.lines = const [],
    this.restLines = const [],
    this.maxLines = 2,
    this.chips = const [],
    this.totalMinor,
    this.totalTone = HistoryTotalTone.green,
    this.voidNote,
    required this.searchText,
    this.filterKeys = const {},
    required this.day,
    this.progress,
    this.progressLabel,
  });

  bool get isVoided =>
      totalTone == HistoryTotalTone.greyStruck || voidNote != null;
}

enum HistorySummaryTone { normal, green, amber, red }

class HistorySummaryItem {
  final String label;
  final String valueText;
  final HistorySummaryTone tone;

  const HistorySummaryItem(
    this.label,
    this.valueText, {
    this.tone = HistorySummaryTone.normal,
  });
}

/// The summary line under the search box.
class HistorySummary {
  final List<HistorySummaryItem> items;

  const HistorySummary(this.items);
}

/// One filter pill in a history screen.
class HistoryFilter {
  final String key;
  final String label;

  const HistoryFilter(this.key, this.label);
}

/// Data + preview seam each history screen implements.
abstract class HistorySource {
  Future<List<HistoryEntry>> load(DateRange range);

  List<HistoryFilter> get filters;

  HistorySummary summarize(List<HistoryEntry> visible);

  Future<void> open(BuildContext context, HistoryEntry entry);
}
