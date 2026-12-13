import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:wholesale_pos_app/features/sales/void_refund_flow.dart';

/// Owner decision 2026-12-13: a refund on void needs two confirmations.
void main() {
  Future<({List<bool> calls, bool? result})> run(
    WidgetTester tester,
    List<String> taps,
  ) async {
    final calls = <bool>[];
    bool? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await runVoidWithRefundConfirmation(context, (
                  confirmed,
                ) async {
                  calls.add(confirmed);
                  if (!confirmed) {
                    throw const VoidRefundRequiredException(250000);
                  }
                });
              },
              child: const Text('Void'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Void'));
    await tester.pumpAndSettle();
    for (final label in taps) {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }
    return (calls: calls, result: result);
  }

  testWidgets('both confirmations refund and void', (tester) async {
    final r = await run(tester, ['Continue', 'Refund 2,500.00 Br and void']);
    expect(r.calls, [false, true]);
    expect(r.result, isTrue);
  });

  testWidgets('cancelling the second confirmation voids nothing', (
    tester,
  ) async {
    final r = await run(tester, ['Continue', 'Cancel']);
    expect(r.calls, [false]);
    expect(r.result, isFalse);
  });

  testWidgets('cancelling the first confirmation voids nothing', (
    tester,
  ) async {
    final r = await run(tester, ['Cancel']);
    expect(r.calls, [false]);
    expect(r.result, isFalse);
  });
}
