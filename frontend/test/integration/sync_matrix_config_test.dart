// Unit tests for the live sync matrix guard — no network, no database.
// The matrix WRITES to whatever tenant the URLs point at, so the guard must
// skip without credentials and refuse the production project outright.
import 'package:flutter_test/flutter_test.dart';

import 'sync_matrix_config.dart';

void main() {
  const staging = {
    'MATRIX_LICENSE_URL':
        'https://staging-a.supabase.co/functions/v1/licensing',
    'MATRIX_API_URL': 'https://staging-a.supabase.co/functions/v1/pos-api',
    'MATRIX_SYNC_URL': 'https://staging-a.supabase.co/functions/v1/sync',
  };

  Map<String, String> fullEnv([Map<String, String> overrides = const {}]) => {
    'MATRIX_CODE': 'code',
    'MATRIX_USER': 'user',
    'MATRIX_PASS': 'pass',
    ...staging,
    ...overrides,
  };

  test('unset variables skip the run', () {
    expect(SyncMatrixConfig.fromEnvironment(const {}), isNull);
  });

  test('a partially set environment still skips', () {
    expect(
      SyncMatrixConfig.fromEnvironment(const {
        'MATRIX_CODE': 'code',
        'MATRIX_USER': 'user',
      }),
      isNull,
    );
    // Credentials alone are not enough: all three URLs are required too.
    expect(
      SyncMatrixConfig.fromEnvironment(const {
        'MATRIX_CODE': 'code',
        'MATRIX_USER': 'user',
        'MATRIX_PASS': 'pass',
      }),
      isNull,
    );
  });

  test('the production project ref in any URL refuses the run', () {
    for (final (key, ref) in [
      for (final ref in SyncMatrixConfig.productionRefs)
        for (final key in [
          'MATRIX_LICENSE_URL',
          'MATRIX_API_URL',
          'MATRIX_SYNC_URL',
        ])
          (key, ref),
    ]) {
      expect(
        () => SyncMatrixConfig.fromEnvironment(
          fullEnv({
            key: 'https://$ref.supabase.co/functions/v1/x',
          }),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            SyncMatrixConfig.refusalMessage,
          ),
        ),
        reason: '$key pointing at production must refuse',
      );
    }
  });

  test('three staging URLs with all credentials are allowed', () {
    final config = SyncMatrixConfig.fromEnvironment(fullEnv());
    expect(config, isNotNull);
    expect(config!.licensingUrl, staging['MATRIX_LICENSE_URL']);
    expect(config.apiUrl, staging['MATRIX_API_URL']);
    expect(config.syncUrl, staging['MATRIX_SYNC_URL']);
    expect(config.code, 'code');
    expect(config.user, 'user');
    expect(config.password, 'pass');
  });
}
