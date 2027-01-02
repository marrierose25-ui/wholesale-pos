import 'dart:convert';
import 'dart:io' show Platform;

import 'package:sqflite/sqflite.dart';

import 'package:pos_contracts/pos_contracts.dart';

import '../database/local_database.dart';
import 'activation_client.dart';
import 'device_fingerprint.dart';
import 'license_validator.dart';

/// Turns a pasted code into a stored, device-bound licence.
///
/// One implementation for both entry points: the first-run activation screen
/// and the "not activated for cloud sync" action in Settings. The second one
/// matters because a PC carrying a pre-Phase-17 `license.key` validates locally
/// (no tenant inside it) and is refused by the sync gateway, so it can only
/// join the cloud by redeeming the shop's activation code — without losing its
/// local ledger.
///
/// Two code shapes are accepted:
///  * a short opaque code (e.g. "MERCA-7Q2F-…") — redeemed against the
///    licensing Edge Function, which returns a v2 licence bound to this
///    device's fingerprint;
///  * a full signed payload (`base64url.base64url`) — verified locally, as the
///    device-unbound licences without a device id require.
class DeviceActivation {
  /// Signed payload validated offline on every startup.
  static const String licenseCodeKey = 'license_code';

  /// Short code kept so Settings → My devices can call the seat endpoints.
  static const String activationCodeKey = 'activation_code';

  static Future<DeviceActivationResult> redeem(
    Database db,
    String input, {
    ActivationClient? client,
    String? deviceName,
    String? verificationKeyHex,
  }) async {
    final trimmed = input.trim();
    if (trimmed.isEmpty) {
      return const DeviceActivationResult.failed('Enter the activation code.');
    }

    final String fingerprint;
    try {
      fingerprint = await DeviceFingerprint.get(db);
    } catch (_) {
      return const DeviceActivationResult.failed(
        'Could not compute a device fingerprint; restart the app.',
      );
    }

    final String licenseToStore;
    if (trimmed.contains('.')) {
      final result = await LicenseValidator.validateLicense(
        licenseText: trimmed,
        deviceFingerprint: fingerprint,
        verificationKeyHex: verificationKeyHex,
      );
      if (result == null || result['error'] != null) {
        return DeviceActivationResult.failed(
          result?['error'] as String? ?? 'Invalid license code.',
        );
      }
      licenseToStore = trimmed;
    } else {
      final activationClient = client ?? ActivationClient();
      if (!activationClient.isConfigured) {
        return const DeviceActivationResult.failed(
          'Activation server is not configured on this build. Ask your '
          'provider to rebuild with '
          '--dart-define=WHOLESALE_POS_LICENSE_FN_URL=<url>.',
        );
      }
      final response = await activationClient.activateDevice(
        activationCode: trimmed,
        deviceFingerprint: fingerprint,
        deviceName:
            deviceName ?? Platform.localHostname,
      );
      if (!response.ok) {
        return DeviceActivationResult.failed(
          response.error ?? 'Activation failed.',
        );
      }
      final returned = response.licenseCode!;
      // Defense-in-depth: never trust the server's word — verify the signed
      // payload with the baked Ed25519 public key before accepting it.
      final verify = await LicenseValidator.validateLicense(
        licenseText: returned,
        deviceFingerprint: fingerprint,
        verificationKeyHex: verificationKeyHex,
      );
      if (verify == null || verify['error'] != null) {
        // Surface the validator's own wording. The most common cause is a
        // release built without --dart-define=WHOLESALE_POS_LICENSE_PUBLIC_KEY:
        // the server signs correctly and the client then fails closed, which
        // used to be reported as a bare "invalid license".
        final detail = verify?['error'] as String?;
        return DeviceActivationResult.failed(
          detail == null
              ? 'Server returned an invalid license.'
              : 'Server returned an invalid license: $detail',
        );
      }
      licenseToStore = returned;
      await LocalDatabase.setSetting(db, activationCodeKey, trimmed);
    }

    await LocalDatabase.setSetting(db, licenseCodeKey, licenseToStore);
    return const DeviceActivationResult.success();
  }

  /// A license lasts a year. This asks for a new one a month after the last, so
  /// a device that sees the internet now and then never runs out. A refusal or
  /// no internet changes nothing. Returns the day the license ends, or null
  /// when this device has none from the server.
  static Future<DateTime?> renewIfDue(
    Database db, {
    ActivationClient? client,
    String? verificationKeyHex,
    DateTime? now,
  }) async {
    final dates = _dates(await LocalDatabase.getSetting(db, licenseCodeKey));
    final code = await LocalDatabase.getSetting(db, activationCodeKey);
    if (dates == null || code == null || code.isEmpty) return dates?.end;
    final age = (now ?? DateTime.now()).difference(dates.issued);
    if (age < const Duration(days: 30)) return dates.end;
    await redeem(
      db,
      code,
      client: client,
      verificationKeyHex: verificationKeyHex,
    );
    return _dates(await LocalDatabase.getSetting(db, licenseCodeKey))?.end;
  }

  static ({DateTime issued, DateTime end})? _dates(String? license) {
    try {
      final payload =
          jsonDecode(
                utf8.decode(
                  base64Url.decode(
                    base64Url.normalize(license!.trim().split('.').first),
                  ),
                ),
              )
              as Map;
      return (
        issued: DateTime.parse(payload['issued_at'] as String),
        end: DateTime.parse(payload['expires_at'] as String),
      );
    } catch (_) {
      return null;
    }
  }
}
