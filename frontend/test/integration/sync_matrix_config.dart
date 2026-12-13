import 'dart:io';

/// Resolved configuration for the live sync matrix, or `null` when the run
/// must skip. Lives in its own file so the guard logic is unit-testable
/// without touching the network or SQLite.
class SyncMatrixConfig {
  const SyncMatrixConfig({
    required this.licensingUrl,
    required this.apiUrl,
    required this.syncUrl,
    required this.code,
    required this.user,
    required this.password,
  });

  final String licensingUrl;
  final String apiUrl;
  final String syncUrl;
  final String code;
  final String user;
  final String password;

  /// The production Supabase project ref. The matrix WRITES to its tenant
  /// (users, products, sales, voids, finance), so any URL pointing here is
  /// refused before a single network call is made.
  static const productionRef = 'trcthxyyuapwavzeisvm';

  static const refusalMessage =
      'Refusing to run the live sync matrix against production.';

  static const envVars = [
    'MATRIX_CODE',
    'MATRIX_USER',
    'MATRIX_PASS',
    'MATRIX_LICENSE_URL',
    'MATRIX_API_URL',
    'MATRIX_SYNC_URL',
  ];

  /// Null when any of the six MATRIX_* variables is absent or blank — the
  /// whole group then skips, so a live run can never be mistaken for a
  /// passing offline suite. Throws [StateError] with [refusalMessage] when a
  /// supplied URL contains [productionRef].
  static SyncMatrixConfig? fromEnvironment([
    Map<String, String>? env,
  ]) {
    final source = env ?? Platform.environment;
    String read(String key) => (source[key] ?? '').trim();

    final licensingUrl = read('MATRIX_LICENSE_URL');
    final apiUrl = read('MATRIX_API_URL');
    final syncUrl = read('MATRIX_SYNC_URL');
    for (final url in [licensingUrl, apiUrl, syncUrl]) {
      if (url.contains(productionRef)) {
        throw StateError(refusalMessage);
      }
    }

    final code = read('MATRIX_CODE');
    final user = read('MATRIX_USER');
    final password = read('MATRIX_PASS');
    if (code.isEmpty ||
        user.isEmpty ||
        password.isEmpty ||
        licensingUrl.isEmpty ||
        apiUrl.isEmpty ||
        syncUrl.isEmpty) {
      return null;
    }
    return SyncMatrixConfig(
      licensingUrl: licensingUrl,
      apiUrl: apiUrl,
      syncUrl: syncUrl,
      code: code,
      user: user,
      password: password,
    );
  }
}
