import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

import '../theme/app_design.dart';
import '../utils/date_formatter.dart';

/// Is the date of this device right? A till that lost its battery comes back
/// in 2010 and puts today's sales there, and nobody sees why the day is empty.
/// The cloud's answers say what time it is; the newest such time is kept, so a
/// clock that went back is noticed without a connection too.
class ClockWatch extends http.BaseClient {
  ClockWatch(this._db, {http.Client? client, DateTime Function()? now})
    : _inner = client ?? http.Client(),
      _now = now ?? DateTime.now;

  final Database _db;
  final http.Client _inner;
  final DateTime Function() _now;
  static const settingKey = 'cloud_time_seen';
  static const _allowed = Duration(hours: 1);

  /// True while the date is wrong; [ClockWarning] shows it on every page.
  static final wrong = ValueNotifier<bool>(false);

  DateTime? _seen;

  Future<void> start() async {
    _seen = DateTime.tryParse(
      await LocalDatabase.getSetting(_db, settingKey) ?? '',
    );
    _compareWithSeen();
  }

  void _compareWithSeen() {
    final seen = _seen;
    wrong.value = seen != null && _now().isBefore(seen.subtract(_allowed));
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    try {
      final answer = await _inner.send(request);
      _told(answer.headers['date']);
      return answer;
    } catch (error) {
      _compareWithSeen();
      // A date years away: the connection itself is refused.
      if ('$error'.contains('certificate has expired') ||
          '$error'.contains('certificate is not yet valid')) {
        wrong.value = true;
      }
      rethrow;
    }
  }

  void _told(String? header) {
    final DateTime cloud;
    try {
      cloud = HttpDate.parse(header ?? '');
    } on FormatException {
      return;
    }
    wrong.value = _now().difference(cloud).abs() > _allowed;
    if (_seen != null && cloud.difference(_seen!) < _allowed) return;
    _seen = cloud;
    unawaited(
      LocalDatabase.setSetting(
        _db,
        settingKey,
        cloud.toIso8601String(),
      ).catchError((_) {}),
    );
  }
}

class ClockWarning extends StatelessWidget {
  const ClockWarning({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: ClockWatch.wrong,
    child: child,
    builder: (context, wrong, child) => Column(
      children: [
        if (wrong)
          Material(
            color: AppDesign.danger,
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Text(
                  'The date or time of this device is wrong: '
                  '${formatDayShortCore(DateTime.now())}. Set it right in the '
                  'settings of the device, or sales go to the wrong day.',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
        Expanded(child: child!),
      ],
    ),
  );
}
