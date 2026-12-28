import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:pos_contracts/pos_contracts.dart';

/// The daily backup in the owner's own Google Drive.
///
/// Once a day, while the owner is signed in, the normal backup file is made,
/// compressed and put in the Drive folder [folderName]. It is one file, updated
/// every day: each backup holds the whole shop, so the newest is enough, and
/// Google keeps the older versions of a file for a while.
///
/// The id of the file is kept in the shop's database. A new or emptied device
/// has no id and starts its own file, so it can never write over a good backup.
///
/// The app asks only for `drive.file`: it sees the files it made itself and
/// nothing else in that Drive.
///
/// Signing in uses Google's flow for TVs (a short code typed on any phone or
/// computer), so one Google client serves Windows and Android and the app
/// needs no browser of its own.
class DriveBackup {
  static const _clientId = String.fromEnvironment('DRIVE_CLIENT_ID');
  static const _clientSecret = String.fromEnvironment('DRIVE_CLIENT_SECRET');

  /// False in a build made without the Google client: the setting is hidden.
  static const available = _clientId != '' && _clientSecret != '';

  static const folderName = 'Wholesale POS backups';
  static const fileName = 'wholesale_pos_backup.json.gz';
  static const _settingKey = 'drive_backup';

  final LocalDataOps ops;
  final http.Client _http;
  final DateTime Function() _now;

  DriveBackup(this.ops, {http.Client? client, DateTime Function()? now})
    : _http = client ?? http.Client(),
      _now = now ?? DateTime.now;

  final ValueNotifier<DriveBackupState> state = ValueNotifier(
    const DriveBackupState(),
  );
  bool _loaded = false;
  Future<void>? _running;
  DateTime? _lastTry;

  Future<void> load() async {
    if (_loaded) return;
    final raw = await ops.getSetting(_settingKey);
    _loaded = true;
    if (raw == null || raw.isEmpty) return;
    final m = jsonDecode(raw) as Map<String, dynamic>;
    state.value = DriveBackupState(
      refreshToken: m['refresh_token'] as String?,
      email: m['email'] as String?,
      lastAt: DateTime.tryParse(m['last_at'] as String? ?? ''),
      error: m['error'] as String?,
      fileId: m['file_id'] as String?,
    );
  }

  Future<void> _save(DriveBackupState next) async {
    state.value = next;
    await ops.setSetting(
      _settingKey,
      jsonEncode({
        'refresh_token': next.refreshToken,
        'email': next.email,
        'last_at': next.lastAt?.toIso8601String(),
        'error': next.error,
        'file_id': next.fileId,
      }),
    );
  }

  Future<Map<String, dynamic>> _oauth(
    String path,
    Map<String, String> body,
  ) async {
    final r = await _http
        .post(
          Uri.https('oauth2.googleapis.com', path),
          body: {'client_id': _clientId, ...body},
        )
        .timeout(const Duration(seconds: 30));
    final decoded = r.body.isEmpty ? null : jsonDecode(r.body);
    return decoded is Map<String, dynamic> ? decoded : const {};
  }

  /// Step 1: the code the owner types at [DriveCode.url].
  Future<DriveCode> startConnect() async {
    final m = await _oauth('/device/code', {
      'scope': 'https://www.googleapis.com/auth/drive.file',
    });
    final code = m['device_code'];
    if (code is! String) throw Exception('Google did not give a code.');
    return DriveCode(
      deviceCode: code,
      userCode: m['user_code'] as String,
      url: m['verification_url'] as String,
      interval: Duration(seconds: (m['interval'] as num?)?.toInt() ?? 5),
      expiresAt: _now().add(
        Duration(seconds: (m['expires_in'] as num?)?.toInt() ?? 1800),
      ),
    );
  }

  /// Step 2: one look whether the owner has said yes. True = connected.
  Future<bool> checkConnect(DriveCode code) async {
    final m = await _oauth('/token', {
      'client_secret': _clientSecret,
      'device_code': code.deviceCode,
      'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
    });
    final token = m['refresh_token'];
    if (token is String) {
      String? email;
      try {
        final about = await _drive(
          'GET',
          Uri.https('www.googleapis.com', '/drive/v3/about', {
            'fields': 'user(emailAddress)',
          }),
          m['access_token'] as String,
        );
        email = (jsonDecode(about.body)['user'] as Map)['emailAddress'];
      } catch (_) {
        // Only a label; the connection stands without it.
      }
      _lastTry = null;
      await _save(
        DriveBackupState(
          refreshToken: token,
          email: email,
          fileId: state.value.fileId,
        ),
      );
      return true;
    }
    switch (m['error']) {
      case 'authorization_pending' || 'slow_down':
        if (_now().isBefore(code.expiresAt)) return false;
        throw Exception('The code is too old. Try again.');
      case 'access_denied':
        throw Exception('Google Drive was not allowed.');
      default:
        throw Exception('The code is not valid any more. Try again.');
    }
  }

  Future<void> disconnect() async {
    final token = state.value.refreshToken;
    await _save(DriveBackupState(fileId: state.value.fileId));
    if (token == null) return;
    try {
      await _oauth('/revoke', {'token': token});
    } catch (_) {
      // Offline: the token is gone from this device all the same.
    }
  }

  /// Called every few minutes. Makes today's backup if there is none; after a
  /// failure it waits an hour. Never throws: selling goes on.
  Future<void> backUpIfDue(String ownerId) async {
    try {
      await load();
      final now = _now();
      final last = state.value.lastAt;
      if (!state.value.connected ||
          (last != null &&
              last.year == now.year &&
              last.month == now.month &&
              last.day == now.day) ||
          (_lastTry != null &&
              now.difference(_lastTry!) < const Duration(hours: 1))) {
        return;
      }
      await backUpNow(ownerId);
    } catch (_) {
      // Kept in state.error for Settings.
    }
  }

  /// True when the backups stopped a week ago or more.
  bool get isStale {
    final s = state.value;
    return s.error != null &&
        s.lastAt != null &&
        _now().difference(s.lastAt!) > const Duration(days: 7);
  }

  Future<void> backUpNow(String ownerId) =>
      _running ??= _backUp(ownerId).whenComplete(() => _running = null);

  Future<void> _backUp(String ownerId) async {
    final started = _now();
    _lastTry = started;
    final before = state.value;
    try {
      final access = await _accessToken(before.refreshToken!);
      final path = await ops.exportBackup(userId: ownerId);
      final Uint8List bytes;
      try {
        bytes = await _zip(path);
      } finally {
        await File(path).delete();
      }
      final id = await _upload(access, before.fileId, bytes);
      await _save(before.copyWith(lastAt: started, error: null, fileId: id));
    } catch (e) {
      // Disconnected meanwhile: nothing to report.
      if (state.value.connected) {
        await _save(
          state.value.copyWith(
            lastAt: state.value.lastAt,
            refreshToken: e is _SignedOut ? '' : null,
            error: e is _SignedOut
                ? 'Google Drive is not connected any more. Connect it again.'
                : e is DriveException
                ? e.message
                : 'No connection to Google Drive. It will try again.',
          ),
        );
      }
      rethrow;
    }
  }

  static Future<Uint8List> _zip(String path) async {
    final out = BytesBuilder(copy: false);
    await File(path).openRead().transform(gzip.encoder).forEach(out.add);
    return out.takeBytes();
  }

  Future<String> _accessToken(String refreshToken) async {
    final m = await _oauth('/token', {
      'client_secret': _clientSecret,
      'refresh_token': refreshToken,
      'grant_type': 'refresh_token',
    });
    final token = m['access_token'];
    if (token is String) return token;
    if (m['error'] == 'invalid_grant') throw const _SignedOut();
    throw const DriveException('Google did not answer. It will try again.');
  }

  Future<http.Response> _drive(
    String method,
    Uri url,
    String access, {
    Object? json,
  }) async {
    final request = http.Request(method, url)
      ..headers['authorization'] = 'Bearer $access';
    if (json != null) {
      request.headers['content-type'] = 'application/json; charset=UTF-8';
      request.body = jsonEncode(json);
    }
    return _ok(
      await http.Response.fromStream(
        await _http.send(request).timeout(const Duration(seconds: 60)),
      ),
    );
  }

  /// False when the owner removed the file, or another Google account is
  /// connected now.
  Future<bool> _exists(String access, String id) async {
    try {
      final r = await _drive(
        'GET',
        _file(_files, id).replace(queryParameters: {'fields': 'trashed'}),
        access,
      );
      return jsonDecode(r.body)['trashed'] != true;
    } on DriveException catch (e) {
      if (e.status == 404) return false;
      rethrow;
    }
  }

  static Uri _file(Uri files, String id) =>
      files.replace(path: '${files.path}/$id');

  static http.Response _ok(http.Response r) {
    if (r.statusCode < 300) return r;
    throw DriveException(
      r.body.contains('storageQuotaExceeded')
          ? 'Google Drive is full. Make some room in it.'
          : 'Google Drive refused the backup (${r.statusCode}).',
      status: r.statusCode,
    );
  }

  static final _files = Uri.https('www.googleapis.com', '/drive/v3/files');

  Future<String> _folder(String access) async {
    const type = 'application/vnd.google-apps.folder';
    final found = await _drive(
      'GET',
      _files.replace(
        queryParameters: {
          'q':
              "name = '$folderName' and mimeType = '$type' and trashed = false",
          'orderBy': 'createdTime',
          'fields': 'files(id)',
        },
      ),
      access,
    );
    final files = jsonDecode(found.body)['files'] as List;
    if (files.isNotEmpty) return files.first['id'] as String;
    final made = await _drive(
      'POST',
      _files,
      access,
      json: {'name': folderName, 'mimeType': type},
    );
    return jsonDecode(made.body)['id'] as String;
  }

  /// Gives the id of the file. A cut upload leaves the old content in place:
  /// Google swaps it only when the last byte has arrived.
  Future<String> _upload(String access, String? id, Uint8List bytes) async {
    final update = id != null && await _exists(access, id);
    final files = Uri.https('www.googleapis.com', '/upload/drive/v3/files', {
      'uploadType': 'resumable',
      'fields': 'id',
    });
    // Resumable: the simple upload stops at 5 MB.
    final session = await _drive(
      update ? 'PATCH' : 'POST',
      update ? _file(files, id) : files,
      access,
      json: {
        'name': fileName,
        'mimeType': 'application/gzip',
        if (!update) 'parents': [await _folder(access)],
      },
    );
    final location = session.headers['location'];
    if (location == null) {
      throw const DriveException('Google Drive refused the backup.');
    }
    // shortcut: one PUT, a cut connection starts again in an hour; send it in
    // parts if a shop's file grows past what its line can send in one go.
    final done = _ok(
      await _http
          .put(Uri.parse(location), body: bytes)
          .timeout(const Duration(minutes: 30)),
    );
    return jsonDecode(done.body)['id'] as String;
  }
}

class DriveCode {
  final String deviceCode;
  final String userCode;
  final String url;
  final Duration interval;
  final DateTime expiresAt;

  const DriveCode({
    required this.deviceCode,
    required this.userCode,
    required this.url,
    required this.interval,
    required this.expiresAt,
  });
}

class DriveBackupState {
  /// Null = never connected; empty = Google ended the connection.
  final String? refreshToken;
  final String? email;
  final DateTime? lastAt;
  final String? error;

  /// The one file in Drive that this shop's database writes to.
  final String? fileId;

  const DriveBackupState({
    this.refreshToken,
    this.email,
    this.lastAt,
    this.error,
    this.fileId,
  });

  bool get connected => (refreshToken ?? '').isNotEmpty;

  DriveBackupState copyWith({
    String? refreshToken,
    required DateTime? lastAt,
    required String? error,
    String? fileId,
  }) => DriveBackupState(
    refreshToken: refreshToken ?? this.refreshToken,
    email: email,
    lastAt: lastAt,
    error: error,
    fileId: fileId ?? this.fileId,
  );
}

class DriveException implements Exception {
  final String message;
  final int? status;
  const DriveException(this.message, {this.status});
  @override
  String toString() => 'Exception: $message';
}

class _SignedOut extends DriveException {
  const _SignedOut()
    : super('Google Drive is not connected any more. Connect it again.');
}
