import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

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

  /// Actions whose last request got no answer: what they would show is old or
  /// missing. [onMissing] tells the shell when there are some and when not.
  final _missing = <String>{};
  var _missingBefore = const <String>{};
  void Function(bool missing)? onMissing;

  /// Another page loads now. What the page before could not read is dropped
  /// with the first answer, so the notice does not blink while there is none.
  void startPage() => _missingBefore = {..._missing};

  /// The wait before a dropped request is sent a second time.
  final Duration retryDelay;

  CloudApiClient({
    String? url,
    this.retryDelay = const Duration(seconds: 1),
    http.Client? client,
    this.activationCode = '',
    this.deviceId = '',
  }) : url = url ?? _defaultUrl,
       _client = client ?? http.Client();

  bool get isConfigured => url.isNotEmpty;

  bool get isSignedIn => token != null && token!.isNotEmpty;

  /// What adds money or goods and has no id of its own. When the answer gets
  /// lost the person presses again; the same press then carries the same key,
  /// and the server answers instead of doing it twice.
  static const _countsOnce = {
    'add_cash_movement',
    'faktur_pay',
    'take_bulk_order_line',
    'untake_bulk_order_line',
    'bulk_order_leave_for_pickup',
    'cancel_bulk_order_lines',
    'record_pickup',
    'undo_pickup',
    'update_picklist_items',
    'undo_give_picklist_item',
    'cancel_pickup_remainder',
    'send_pickup_to_warehouse',
    'swap_collect_later',
    'stock_adjust',
    'stock_transfer',
    'create_inventory_product',
    'create_inventory_product_multi',
    'create_store',
    'create_user',
  };
  final _unanswered = <String, (String key, DateTime at)>{};

  /// Every row of a long list. The server answers at most 1000 rows at once,
  /// so the next page is asked until one is not full. A row that moved to the
  /// next page because a new one came in meanwhile counts once.
  Future<List<Map<String, dynamic>>> allRows(
    String action,
    String key, [
    Map<String, dynamic>? body,
  ]) async {
    final byId = <Object?, Map<String, dynamic>>{};
    for (var offset = 0; ; offset += 1000) {
      final json = await call(action, {
        ...?body,
        if (offset > 0) 'offset': offset,
      });
      final rows = json[key];
      if (rows is! List) break;
      for (final row in rows.whereType<Map<String, dynamic>>()) {
        byId[row['id']] = row;
      }
      if (rows.length < 1000) break;
    }
    return byId.values.toList();
  }

  /// Performs one `pos-api` action and returns the decoded body on success.
  ///
  /// [newId] names the body field that carries the id of what this press
  /// makes. The id is made here and kept while the answer is missing, so the
  /// same press again makes nothing twice. It comes back under the same name.
  Future<Map<String, dynamic>> call(
    String action, [
    Map<String, dynamic>? body,
    String? newId,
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
    final keyField = newId ?? 'request_key';
    final press = newId != null || _countsOnce.contains(action)
        ? jsonEncode(payload)
        : null;
    if (press != null) {
      // After ten minutes the same amount again is meant as a second one.
      _unanswered.removeWhere(
        (_, e) => DateTime.now().difference(e.$2).inMinutes >= 10,
      );
      payload[keyField] = _unanswered[press]?.$1 ?? const Uuid().v4();
    }
    final headers = <String, String>{'Content-Type': 'application/json'};
    if (token != null && token!.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    final sent = jsonEncode(_withZone(payload));
    Future<http.Response> send() => _client
        .post(Uri.parse(url), headers: headers, body: sent)
        .timeout(const Duration(seconds: 20));
    http.Response res;
    var resent = false;
    try {
      try {
        res = await send();
      } on http.ClientException {
        // An iPhone drops the first request after the app was in the
        // background, and shop internet blinks. The very same request again
        // is safe: what it makes carries its own id, and a change that was
        // already made is refused (see `resent` below).
        resent = true;
        await Future<void>.delayed(retryDelay);
        res = await send();
      }
    } catch (_) {
      // A timeout or a dropped connection: the server may or may not have
      // acted on the request. Callers that write must check before retrying
      // (WEB-01); everyone else can treat it as any other failure.
      if (press != null) {
        _unanswered[press] = (
          payload[keyField] as String,
          _unanswered[press]?.$2 ?? DateTime.now(),
        );
      }
      if (isSignedIn) {
        _missing.add(action);
        onMissing?.call(true);
      }
      throw CloudApiTimeoutException(
        press == null
            ? null
            : 'No answer from the server. Press again, it counts only once.',
      );
    }
    if (_missing.isNotEmpty) {
      _missing
        ..remove(action)
        ..removeAll(_missingBefore);
      _missingBefore = const {};
      onMissing?.call(_missing.isNotEmpty);
    }
    if (press != null && res.statusCode != 425) _unanswered.remove(press);
    final dynamic decoded;
    try {
      decoded = jsonDecode(res.body);
    } catch (_) {
      throw CloudApiException('Unexpected response from server.');
    }
    if (decoded is! Map<String, dynamic>) {
      throw CloudApiException('Unexpected response from server.');
    }
    if (decoded['ok'] == true) {
      if (newId != null) decoded[newId] ??= payload[newId];
      return decoded;
    }
    final reason = (decoded['error'] as String?) ?? 'Request failed.';
    final error = CloudApiException(
      // The first request may have done it, and then the second is refused.
      resent && press == null && decoded['error'] is String &&
              res.statusCode != 401 && res.statusCode != 403
          ? '$reason The internet was cut for a moment, so it may already be '
                'saved. Refresh and look.'
          : reason,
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

final _noZone = RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?$');

/// `toIso8601String()` of a local time says no zone, and Postgres reads it as
/// UTC: in Addis three hours into the future, where it then beats every later
/// change ("newest wins"). Entities write such strings in `toMap()`, so each
/// one is given its real instant here, the one door to the server.
Object? _withZone(Object? value) => switch (value) {
  final String s when _noZone.hasMatch(s) =>
    DateTime.parse(s).toUtc().toIso8601String(),
  final Map<Object?, Object?> m => {
    for (final MapEntry(:key, :value) in m.entries) key: _withZone(value),
  },
  final List<Object?> l => [for (final v in l) _withZone(v)],
  _ => value,
};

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
  CloudApiTimeoutException([String? message])
    : super(message ?? 'Could not reach the server.');
}

/// Serializes an instant for a `timestamptz` parameter as UTC ISO-8601.
///
/// A `DateTime` assembled from local calendar parts serializes with no offset
/// at all, so Postgres read 09:00 in Addis as 09:00 UTC — three hours late.
/// Every period filter was therefore shifted, and "today" started three hours
/// into the past (audit #12). Converting first pins the real instant.
String isoInstant(DateTime t) => t.toUtc().toIso8601String();
