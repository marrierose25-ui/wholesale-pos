import 'package:flutter/foundation.dart';
import 'package:pos_contracts/pos_contracts.dart';

/// The six presets offered by the shared [PeriodButton] (Task 3.1).
enum DataPeriodPreset {
  today('Today'),
  yesterday('Yesterday'),
  thisWeek('This week'),
  thisMonth('This month'),
  lastMonth('Last month'),
  custom('Custom range');

  const DataPeriodPreset(this.label);

  /// Display label in the button and the sheet.
  final String label;
}

/// One shared period for every tab on a screen (Task 3.1).
///
/// Ranges are local business days: each boundary is local midnight, the end is
/// exclusive (the start of the day after the last included day), and weeks
/// start on Monday. [clock] is injectable so tests can pin month and year
/// edges without touching the system clock.
class PeriodController extends ChangeNotifier {
  PeriodController({
    DataPeriodPreset preset = DataPeriodPreset.today,
    DateTime Function()? clock,
  }) : this._(preset, clock ?? DateTime.now);

  /// Starts on the full history range (used by history screens whose existing
  /// default was "all time"). The sheet still offers the six presets; picking
  /// any of them leaves the all-time state.
  PeriodController.allTime({DateTime Function()? clock})
    : this._(DataPeriodPreset.custom, clock ?? DateTime.now, allTime: true);

  PeriodController._(this._preset, this._clock, {bool allTime = false})
    : _customRange = allTime ? DateRange.allTime() : null,
      _isAllTime = allTime;

  final DateTime Function() _clock;
  DataPeriodPreset _preset;
  DateRange? _customRange;
  bool _isAllTime = false;

  DataPeriodPreset get preset => _preset;
  bool get isCustom => _preset == DataPeriodPreset.custom;
  bool get isAllTime => _isAllTime;
  DateRange? get customRange => _customRange;

  /// Local midnight of the clock's current day.
  DateTime get today {
    final now = _clock();
    return DateTime(now.year, now.month, now.day);
  }

  /// The selected period as a half-open local-day [DateRange].
  DateRange get range {
    final day = today;
    switch (_preset) {
      case DataPeriodPreset.today:
        return _dayRange(day);
      case DataPeriodPreset.yesterday:
        return _dayRange(DateTime(day.year, day.month, day.day - 1));
      case DataPeriodPreset.thisWeek:
        final start = DateTime(
          day.year,
          day.month,
          day.day - (day.weekday - DateTime.monday),
        );
        return DateRange(
          start: start,
          end: DateTime(start.year, start.month, start.day + 7),
        );
      case DataPeriodPreset.thisMonth:
        return DateRange(
          start: DateTime(day.year, day.month, 1),
          end: DateTime(day.year, day.month + 1, 1),
        );
      case DataPeriodPreset.lastMonth:
        return DateRange(
          start: DateTime(day.year, day.month - 1, 1),
          end: DateTime(day.year, day.month, 1),
        );
      case DataPeriodPreset.custom:
        return _customRange ?? _dayRange(day);
    }
  }

  /// Label shown on the button. A custom range reads `30/01–02/02`.
  String get label {
    if (_isAllTime) return 'All time';
    if (!isCustom) return _preset.label;
    final custom = _customRange;
    if (custom == null) return DataPeriodPreset.custom.label;
    final lastDay = DateTime(
      custom.end.year,
      custom.end.month,
      custom.end.day - 1,
    );
    return '${_fmt(custom.start)}–${_fmt(lastDay)}';
  }

  static DateRange _dayRange(DateTime day) =>
      DateRange(start: day, end: DateTime(day.year, day.month, day.day + 1));

  static String _fmt(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}';

  /// Selects a preset. [DataPeriodPreset.custom] is ignored here because it
  /// needs picked dates — use [selectCustom].
  void selectPreset(DataPeriodPreset preset) {
    if (preset == DataPeriodPreset.custom) return;
    _preset = preset;
    _isAllTime = false;
    notifyListeners();
  }

  /// Selects an inclusive custom calendar-day range.
  void selectCustom(DateTime startDay, DateTime endDay) {
    _preset = DataPeriodPreset.custom;
    _customRange = DateRange.custom(startDay, endDay);
    _isAllTime = false;
    notifyListeners();
  }

  /// Restores the full-history default.
  void selectAllTime() {
    _preset = DataPeriodPreset.custom;
    _customRange = DateRange.allTime();
    _isAllTime = true;
    notifyListeners();
  }
}
