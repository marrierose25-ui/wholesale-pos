import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/core/backup/drive_backup.dart';
import 'package:wholesale_pos_app/features/settings/drive_backup_tile.dart';

class _Paths extends PathProviderPlatform {
  final String dir;
  _Paths(this.dir);
  @override
  Future<String?> getApplicationDocumentsPath() async => dir;
}

/// A stand-in for Google: codes, tokens and one Drive folder.
class _Google {
  bool saidYes = false;
  bool revoked = false;
  bool offline = false;
  final folders = <String>[];
  final files = <String, List<int>>{};
  final trashed = <String>{};
  bool cutUpload = false;
  final calls = <String>[];

  http.Response _json(Object body, [int status = 200]) =>
      http.Response(jsonEncode(body), status);

  Future<http.Response> handle(http.Request r) async {
    if (offline) throw http.ClientException('no line');
    calls.add('${r.method} ${r.url.path}');
    switch (r.url.path) {
      case '/device/code':
        expect(
          r.bodyFields['scope'],
          'https://www.googleapis.com/auth/drive.file',
        );
        return _json({
          'device_code': 'dev',
          'user_code': 'ABCD-EFGH',
          'verification_url': 'https://www.google.com/device',
          'interval': 5,
          'expires_in': 1800,
        });
      case '/revoke':
        revoked = true;
        return _json({});
      case '/token':
        if (r.bodyFields['grant_type'] == 'refresh_token') {
          return revoked
              ? _json({'error': 'invalid_grant'}, 400)
              : _json({'access_token': 'access'});
        }
        return saidYes
            ? _json({'access_token': 'access', 'refresh_token': 'secret-token'})
            : _json({'error': 'authorization_pending'}, 428);
    }
    expect(r.headers['authorization'] ?? 'Bearer access', 'Bearer access');
    switch ((r.method, r.url.path)) {
      case ('GET', '/drive/v3/about'):
        return _json({
          'user': {'emailAddress': 'owner@shop.test'},
        });
      case ('GET', '/drive/v3/files'):
        return _json({
          'files': [
            for (final n in folders) {'id': n},
          ],
        });
      case ('GET', final path):
        final id = path.split('/').last;
        return files.containsKey(id)
            ? _json({'trashed': trashed.contains(id)})
            : _json({}, 404);
      case ('POST', '/drive/v3/files'):
        folders.add('folder');
        return _json({'id': 'folder'});
      case ('POST', '/upload/drive/v3/files'):
        final meta = jsonDecode(r.body) as Map;
        expect(meta['parents'], ['folder']);
        return http.Response(
          '',
          200,
          headers: {
            'location': 'https://www.googleapis.com/up/file${files.length + 1}',
          },
        );
      case ('PATCH', final path):
        expect(jsonDecode(r.body), isNot(contains('parents')));
        return http.Response(
          '',
          200,
          headers: {
            'location': 'https://www.googleapis.com/up/${path.split('/').last}',
          },
        );
      case ('PUT', final path):
        if (cutUpload) throw http.ClientException('cut');
        files[path.split('/').last] = r.bodyBytes;
        return _json({'id': path.split('/').last});
    }
    return _json({}, 404);
  }
}

void main() {
  late Database db;
  late Directory dir;
  late _Google google;
  late DateTime now;
  late DriveBackup drive;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('drive');
    PathProviderPlatform.instance = _Paths(dir.path);
    db = await LocalDatabase.openInMemory();
    for (final (id, role) in [('owner', 'OWNER'), ('cash', 'CASHIER')]) {
      await db.insert('users', {
        'id': id,
        'username': id,
        'password_hash': 'x',
        'salt': 'x',
        'role': role,
        'created_at': '2026-12-25T08:00:00',
      });
    }
    google = _Google();
    now = DateTime(2026, 12, 25, 9);
    drive = DriveBackup(
      SqliteLocalDataOps(db),
      client: MockClient(google.handle),
      now: () => now,
    );
  });

  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  Future<void> connect() async {
    final code = await drive.startConnect();
    expect(await drive.checkConnect(code), isFalse);
    google.saidYes = true;
    expect(await drive.checkConnect(code), isTrue);
  }

  test('one file, updated once a day, nothing is left on the device', () async {
    await drive.backUpIfDue('owner');
    expect(google.calls, isEmpty, reason: 'not connected');

    await connect();
    expect(drive.state.value.email, 'owner@shop.test');
    for (var day = 0; day < 33; day++) {
      await drive.backUpIfDue('owner');
      await drive.backUpIfDue('owner');
      now = now.add(const Duration(days: 1));
    }
    expect(google.folders, hasLength(1));
    expect(google.files, hasLength(1));
    expect(google.calls.where((c) => c.startsWith('PUT')), hasLength(33));
    expect(dir.listSync(), isEmpty);
    expect(drive.state.value.error, isNull);
  });

  test('the file restores, and holds no key to Google or to the cloud',
      () async {
    await LocalDatabase.setSetting(db, 'actor_grant:owner', 'grant-secret');
    await connect();
    await drive.backUpNow('owner');
    final bytes = google.files.values.single;
    final text = utf8.decode(gzip.decode(bytes));
    expect(text, isNot(contains('secret-token')));
    expect(text, isNot(contains('grant-secret')));

    final file = File('${dir.path}/from_drive.json.gz')
      ..writeAsBytesSync(bytes);
    await db.delete('users', where: "id = 'cash'");
    await DataImporter.importFromJson(
      db,
      file.path,
      requestingUserId: 'owner',
    );
    expect(await db.query('users', where: "id = 'cash'"), hasLength(1));
  });

  test('a good backup is never lost', () async {
    await connect();
    await drive.backUpNow('owner');
    final good = google.files['file1'];

    // A cut upload leaves it as it was.
    google.cutUpload = true;
    await expectLater(drive.backUpNow('owner'), throwsException);
    expect(google.files['file1'], same(good));
    google.cutUpload = false;

    // Connected again: still the same file.
    await drive.disconnect();
    google
      ..revoked = false
      ..saidYes = false;
    await connect();
    await drive.backUpNow('owner');
    expect(google.files.keys, ['file1']);

    // A new or emptied device does not know the file and makes its own.
    final kept = google.files['file1'];
    await LocalDatabase.setSetting(db, 'drive_backup', '');
    drive = DriveBackup(
      SqliteLocalDataOps(db),
      client: MockClient(google.handle),
      now: () => now,
    );
    google.saidYes = false;
    await connect();
    await drive.backUpNow('owner');
    expect(google.files.keys, ['file1', 'file2']);
    expect(google.files['file1'], same(kept));

    // In the bin at Google: a new file, not one that disappears.
    google.trashed.add('file2');
    await drive.backUpNow('owner');
    expect(google.files.keys, ['file1', 'file2', 'file3']);
  });

  test('no line: selling goes on and it tries again after an hour', () async {
    await connect();
    google.offline = true;
    await drive.backUpIfDue('owner');
    expect(drive.state.value.error, contains('try again'));
    google.offline = false;
    now = now.add(const Duration(minutes: 30));
    await drive.backUpIfDue('owner');
    expect(google.files, isEmpty);
    now = now.add(const Duration(minutes: 31));
    await drive.backUpIfDue('owner');
    expect(google.files, hasLength(1));
    expect(drive.state.value.error, isNull);
  });

  test('taken away at Google: it says so and is stale after a week', () async {
    await connect();
    await drive.backUpNow('owner');
    google.revoked = true;
    now = now.add(const Duration(days: 1));
    await drive.backUpIfDue('owner');
    expect(drive.state.value.connected, isFalse);
    expect(drive.state.value.error, contains('Connect it again'));
    expect(drive.isStale, isFalse);
    now = now.add(const Duration(days: 7));
    expect(drive.isStale, isTrue);
  });

  test('a cashier can not make one', () async {
    await connect();
    await expectLater(drive.backUpNow('cash'), throwsException);
    expect(google.files, isEmpty);
  });

  testWidgets('Settings shows the code and closes when the owner said yes', (
    tester,
  ) async {
    await tester.runAsync(() => drive.load());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DriveBackupTile(backup: drive, ownerId: 'owner'),
        ),
      ),
    );
    await tester.tap(find.text('Google Drive backup'));
    await tester.pumpAndSettle();
    expect(find.text('ABCD-EFGH'), findsOneWidget);
    expect(find.text('google.com/device'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('ABCD-EFGH'), findsNothing);
  });
}
