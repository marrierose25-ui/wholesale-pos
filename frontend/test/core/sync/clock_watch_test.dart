import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/sync/clock_watch.dart';

void main() {
  final cloud = DateTime.utc(2026, 12, 26, 9);
  late Database db;
  setUp(() async => db = await LocalDatabase.openInMemory());
  tearDown(() async {
    ClockWatch.wrong.value = false;
    await db.close();
  });

  ClockWatch watch(DateTime now) => ClockWatch(
    db,
    now: () => now,
    client: MockClient(
      (_) async => http.Response('', 200, headers: {
        'date': HttpDate.format(cloud),
      }),
    ),
  );

  test('a wrong date is seen from the answers of the cloud', () async {
    for (final (off, wrong) in const [
      (Duration(days: 400), true),
      (Duration(minutes: 50), false),
      (Duration(hours: -2), true),
      (Duration.zero, false),
    ]) {
      await watch(cloud.add(off)).get(Uri.parse('http://test.invalid'));
      expect(ClockWatch.wrong.value, wrong, reason: '$off');
    }
  });

  test('a clock that went back is seen without a connection', () async {
    await watch(cloud).get(Uri.parse('http://test.invalid'));
    await pumpEventQueue();
    await watch(DateTime.utc(2010)).start();
    expect(ClockWatch.wrong.value, isTrue);
    await watch(cloud.add(const Duration(days: 3))).start();
    expect(ClockWatch.wrong.value, isFalse);
  });

  testWidgets('the line shows while the date is wrong and goes away', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => ClockWarning(child: child!),
        home: const Scaffold(body: TextField()),
      ),
    );
    await tester.enterText(find.byType(TextField), 'half typed');
    ClockWatch.wrong.value = true;
    await tester.pump();
    expect(find.textContaining('device is wrong'), findsOneWidget);
    expect(find.text('half typed'), findsOneWidget);
    expect(tester.takeException(), isNull);
    ClockWatch.wrong.value = false;
    await tester.pump();
    expect(find.textContaining('device is wrong'), findsNothing);
  });
}
