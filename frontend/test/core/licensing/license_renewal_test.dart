import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Database db;
  late SimpleKeyPairData pair;
  late String publicHex;
  late String fingerprint;
  final now = DateTime.now().toUtc();

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    pair = await (await Ed25519().newKeyPair()).extract();
    publicHex = pair.publicKey.bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    fingerprint = await DeviceFingerprint.get(db);
  });
  tearDown(() => db.close());

  // The server's license: keys in alphabetical order.
  Future<String> license(DateTime issued) async {
    String text(DateTime d) => '${d.toIso8601String().substring(0, 19)}Z';
    final bytes = utf8.encode(
      jsonEncode({
        'activation_code': 'SHOP-1',
        'customer_id': 'shop',
        'device_fingerprint': fingerprint,
        'entitlements': ['pos'],
        'expires_at': text(issued.add(const Duration(days: 365))),
        'format': 'wholesale-pos-license',
        'issued_at': text(issued),
        'product': 'wholesale_pos',
        'version': 2,
      }),
    );
    final signature = await Ed25519().sign(bytes, keyPair: pair);
    return '${base64Url.encode(bytes)}.${base64Url.encode(signature.bytes)}';
  }

  Future<DateTime?> renew(MockClientHandler server) =>
      DeviceActivation.renewIfDue(
        db,
        client: ActivationClient(url: 'https://x', client: MockClient(server)),
        verificationKeyHex: publicHex,
      );

  Future<void> store(DateTime issued) async {
    await LocalDatabase.setSetting(db, 'license_code', await license(issued));
    await LocalDatabase.setSetting(db, 'activation_code', 'SHOP-1');
  }

  for (final days in [31, 300, 364, 366, 800]) {
    test('a license $days days old is renewed for a year', () async {
      await store(now.subtract(Duration(days: days)));
      final fresh = await license(now);
      final end = await renew((request) async {
        expect(jsonDecode(request.body)['activation_code'], 'SHOP-1');
        return http.Response(
          jsonEncode({'ok': true, 'license_code': fresh}),
          200,
        );
      });
      expect(end!.difference(now).inDays, greaterThanOrEqualTo(364));
      expect(await LocalDatabase.getSetting(db, 'license_code'), fresh);
    });
  }

  test('a new license asks nothing', () async {
    await store(now.subtract(const Duration(days: 20)));
    await renew((_) async => fail('no request expected'));
  });

  for (final (name, server) in <(String, MockClientHandler)>[
    ('no internet', (_) async => throw Exception('offline')),
    (
      'a deactivated device',
      (_) async => http.Response(jsonEncode({'ok': false, 'error': 'x'}), 403),
    ),
    (
      'a license signed by somebody else',
      (_) async => http.Response(
        jsonEncode({'ok': true, 'license_code': 'e30.AAAA'}),
        200,
      ),
    ),
  ]) {
    test('$name leaves the old license', () async {
      await store(now.subtract(const Duration(days: 340)));
      final old = await LocalDatabase.getSetting(db, 'license_code');
      final end = await renew(server);
      expect(await LocalDatabase.getSetting(db, 'license_code'), old);
      expect(end!.difference(now).inDays, inInclusiveRange(24, 25));
    });
  }
}
