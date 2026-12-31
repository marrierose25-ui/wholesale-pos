import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:wholesale_pos_app/core/requests/requests.dart';

class _Fake implements ActionRequestRepository {
  final asked = <(String, String)>[];
  final answered = <(String, bool, String?)>[];
  var list_ = <ActionRequest>[];

  @override
  Future<void> ask({
    required String action,
    required String targetId,
    required Map<String, Object?> wanted,
    required String line,
    required String userId,
  }) async => asked.add((action, targetId));

  @override
  Future<List<ActionRequest>> list(String userId) async => list_;

  @override
  Future<void> takeBack(String id, String userId) async {}

  @override
  Future<void> decide(
    String id, {
    required bool yes,
    String? note,
    required String userId,
  }) async => answered.add((id, yes, note));
}

void main() {
  late _Fake fake;
  setUp(() => actionRequests = fake = _Fake());
  tearDown(() => actionRequests = null);

  testWidgets('a step that needs a yes is asked for; another refusal is not', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) {
            context = c;
            return const SizedBox();
          },
        ),
      ),
    );
    Future<bool> offer(String error) => offerToAsk(
      context,
      Exception(error),
      action: 'sale_lower',
      targetId: 'sale-1',
      wanted: const {},
      line: 'Make sale 1 smaller',
      userId: 'dawit',
    );
    expect(await offer('You may not do this.'), isFalse);
    final sent = offer('This needs a yes. Use "Ask".');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ask to make it smaller'));
    await tester.pumpAndSettle();
    expect(find.text('Nothing changes until someone says yes.'), findsOneWidget);
    expect(fake.asked, [('sale_lower', 'sale-1')]);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await sent;
  });

  testWidgets('the card shows who asked and takes a no with its note', (
    tester,
  ) async {
    fake.list_ = [
      ActionRequest(
        id: 'r1',
        action: 'sale_lower',
        targetId: 'sale-1',
        line: 'Make sale 1 smaller',
        askedBy: 'dawit',
        askedByName: 'Dawit',
        askedAt: DateTime.now(),
        status: 'PENDING',
      ),
    ];
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: RequestsCard(userId: 'hana'))),
    );
    await tester.pumpAndSettle();
    expect(find.text('Asked by Dawit'), findsOneWidget);
    await tester.tap(find.text('No…'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'count them first');
    await tester.tap(find.text('Say no').last);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(fake.answered, [('r1', false, 'count them first')]);
  });
}
