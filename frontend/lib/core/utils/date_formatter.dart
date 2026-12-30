/// Shop wall clock: Addis Ababa (EAT) is UTC+3 all year — no DST — so a fixed
/// offset is exact and no timezone database is needed.
///
/// DISPLAY ONLY. Timestamps must keep being stored, compared and synced in
/// their original device-local/UTC form: converting a value before it reaches
/// the database, DateRange filters or the sync outbox would corrupt sync
/// cursors and the Postgres RPCs. Never feed a converted value back into
/// storage or filtering logic.
library;

/// [dt] as wall-clock time in Addis Ababa (EAT, UTC+3).
///
/// Handles both native rows (naive local ISO strings, parsed as device-local)
/// and cloud rows (UTC '...Z' strings): `toUtc()` normalises either to UTC
/// first, then the fixed +3 offset lands on the shop's clock. On a till that
/// already runs on EAT this is an identity — the displayed time never shifts.
DateTime toAddisAbabaTime(DateTime dt) =>
    dt.toUtc().add(const Duration(hours: 3));

/// '16:12' — the time-of-day part of [dt] on the Addis Ababa clock.
String formatAddisTime(DateTime dt) {
  final t = toAddisAbabaTime(dt);
  return '${t.hour.toString().padLeft(2, '0')}:'
      '${t.minute.toString().padLeft(2, '0')}';
}

const List<String> _shortMonths = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// '21 Dec 2026' — the one date style used across the app.
String formatDayShortCore(DateTime day) =>
    '${day.day} ${_shortMonths[day.month - 1]} ${day.year}';

/// 'Dec 21' on the Addis Ababa clock.
String formatMonthDayOf(DateTime dt) {
  final t = toAddisAbabaTime(dt);
  return '${_shortMonths[t.month - 1]} ${t.day}';
}

/// 'Dec 21' from a 'YYYY-MM-DD' database day.
String formatMonthDay(String iso) {
  final parts = iso.split('-');
  if (parts.length < 3) return iso;
  final month = int.tryParse(parts[1]);
  final day = int.tryParse(parts[2]);
  if (month == null || day == null || month < 1 || month > 12) return iso;
  return '${_shortMonths[month - 1]} $day';
}

/// '17 Dec' — day and short month, no year (custom period labels).
String formatDayMonthShort(DateTime day) =>
    '${day.day} ${_shortMonths[day.month - 1]}';

/// '21 Dec 2026' — the calendar date part of [dt] on the Addis Ababa clock.
String formatAddisDate(DateTime dt) =>
    formatDayShortCore(toAddisAbabaTime(dt));

/// '21 Dec 2026 · 07:49' — timestamp on the Addis Ababa clock.
String formatAddisDateTime(DateTime dt) =>
    '${formatAddisDate(dt)} · ${formatAddisTime(dt)}';
