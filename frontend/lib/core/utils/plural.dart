/// Round 5 A11: "1 item" / "2 items" with the plural form chosen by count.
String plural(int n, String one, [String? many]) =>
    '$n ${n == 1 ? one : (many ?? '${one}s')}';
