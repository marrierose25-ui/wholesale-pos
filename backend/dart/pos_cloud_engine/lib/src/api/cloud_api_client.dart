import 'dart:convert';

import 'package:http/http.dart' as http;

/// Thin, testable client over the Supabase Edge Function `pos-api`.
///
/// Mirrors [ActivationClient]'s posture: the only baked value is the function
/// URL (`--dart-define=WHOLESALE_POS_API_URL=...`); no Supabase key ever ships
/// in the bundle. After a successful login the signed session [token] is held
/// here and attached to every subsequent authenticated call as a bearer header,
/// so the repositories stay focused purely on the action/JSON contract.
///
/// Every call returns the server's decoded JSON body on `ok: true`; a refusal
/// or a transport failure throws [CloudApiException] carrying the server's
/// human-readable `error` (never a raw stack or SQL fragment).
class CloudApiClient {
  static const String _defaultUrl = String.fromEnvironment(
    'WHOLESALE_POS_API_URL',
  );

  final String url;
  final http.Client _client;

  /// The shop's activation code — identifies the tenant for `login` /
  /// `setup_owner` / `has_users`. Never used for authenticated actions, which
  /// are scoped by the server from the bearer token. Mutable because the web
  /// activation step captures it at runtime (paste the shop code once).
  String activationCode;

  /// The signed session token from the last successful `login` /
  /// `setup_owner`. Attached as a bearer header to every authenticated call.
  String? token;

  /// Stable per-browser/device id, auto-stamped onto every request body as
  /// `device_id`, and recorded on the shift a till opens for audit history.
  /// The shop runs ONE shared drawer, so it never scopes a lookup: any till's
  /// sale, movement or close refers to the single OPEN shift. Empty until the
  /// backend resolves it (tests, and the unauthenticated login/setup calls,
  /// never need it).
  String deviceId;

  /// Called once per refused call when the server says this session is no
  /// longer valid (the account was disabled or deleted, or its tokens were
  /// revoked). The token is dropped first, so the shell only has to show the
  /// login screen. Detection lives here, on the structured response, so no
  /// caller string-matches error messages (WEB-03).
  void Function()? onSessionInvalid;

  CloudApiClient({
    String? url,
    http.Client? client,
    this.activationCode = '',
    this.deviceId = '',
  }) : url = url ?? _defaultUrl,
       _client = client ?? http.Client();

  bool get isConfigured => url.isNotEmpty;

  bool get isSignedIn => token != null && token!.isNotEmpty;

  /// Performs one `pos-api` action and returns the decoded body on success.
  Future<Map<String, dynamic>> call(
    String action, [
    Map<String, dynamic>? body,
  ]) async {
    if (!isConfigured) {
      throw CloudApiException(
        'Cloud API not configured. Rebuild with '
        '--dart-define=WHOLESALE_POS_API_URL=<url>.',
      );
    }
    final payload = <String, dynamic>{'action': action, ...?body};
    // Stamp the device id for authenticated actions unless the caller already
    // supplied one (an explicit body device_id always wins). Harmless on the
    // unauthenticated calls, which ignore it.
    if (deviceId.isNotEmpty) payload['device_id'] ??= deviceId;
    final headers = <String, String>{'Content-Type': 'application/json'};
    if (token != null && token!.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    final http.Response res;
    try {
      res = await _client
          .post(Uri.parse(url), headers: headers, body: jsonEncode(payload))
          .timeout(const Duration(seconds: 20));
    } catch (_) {
      // A timeout or a dropped connection: the server may or may not have
      // acted on the request. Callers that write must check before retrying
      // (WEB-01); everyone else can treat it as any other failure.
      throw CloudApiTimeoutException();
    }
    final dynamic decoded;
    try {
      decoded = jsonDecode(res.body);
    } catch (_) {
      throw CloudApiException('Unexpected response from server.');
    }
    if (decoded is! Map<String, dynamic>) {
      throw CloudApiException('Unexpected response from server.');
    }
    if (decoded['ok'] == true) return decoded;
    final error = CloudApiException(
      (decoded['error'] as String?) ?? 'Request failed.',
      statusCode: res.statusCode,
      response: decoded,
    );
    if (error.isSessionInvalid && headers.containsKey('Authorization')) {
      token = null;
      onSessionInvalid?.call();
    }
    throw error;
  }
}

/// Raised for a server refusal (`ok: false`) or any transport failure. The
/// message is always safe to surface directly in the UI.
class CloudApiException implements Exception {
  final String message;
  final int? statusCode;
  final Map<String, dynamic>? response;

  CloudApiException(this.message, {this.statusCode, this.response});

  /// The server's refusal for a bearer token whose account is gone, disabled
  /// or revoked (`pos-api` shared/authorization.ts), or for a missing session.
  /// The signed-in user must sign in again; retrying cannot succeed.
  bool get isSessionInvalid =>
      (statusCode == 403 && message == sessionInvalidMessage) ||
      (statusCode == 401 && message == notSignedInMessage);

  static const String sessionInvalidMessage = 'Session no longer valid.';
  static const String notSignedInMessage = 'Not signed in.';
  @override
  String toString() => message;
}

/// The request timed out or the connection dropped, so the outcome is
/// unknown: the server may have committed it. A subclass so every existing
/// `on CloudApiException` still catches it (WEB-01).
class CloudApiTimeoutException extends CloudApiException {
  CloudApiTimeoutException() : super('Could not reach the server.');
}

/// Serializes an instant for a `timestamptz` parameter as UTC ISO-8601.
///
/// A `DateTime` assembled from local calendar parts serializes with no offset
/// at all, so Postgres read 09:00 in Addis as 09:00 UTC — three hours late.
/// Every period filter was therefore shifted, and "today" started three hours
/// into the past (audit #12). Converting first pins the real instant.
String isoInstant(DateTime t) => t.toUtc().toIso8601String();
