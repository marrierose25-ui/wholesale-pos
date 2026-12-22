/// Some tables hold local time without a zone and UTC time with a `Z` in the
/// same column (purchases write UTC, sales write local). As plain text those
/// sort and filter hours apart, so every ORDER BY or range over such a column
/// goes through this: the value as local time.
String localTimeSql(String column) =>
    "(CASE WHEN $column LIKE '%Z' "
    "THEN strftime('%Y-%m-%dT%H:%M:%f', $column, 'localtime') "
    'ELSE $column END)';

/// Lower bound for [localTimeSql], cut to milliseconds because that is all
/// strftime keeps.
String localTimeFrom(DateTime from) =>
    from.toLocal().toIso8601String().substring(0, 23);
