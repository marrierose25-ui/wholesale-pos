import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wholesale_pos_app/core/shell/screen_edges.dart';

void main() {
  Future<MediaQueryData> seen(
    WidgetTester tester,
    EdgeInsets edges, {
    double keyboard = 0,
  }) async {
    late MediaQueryData inside;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: MediaQueryData(
            size: const Size(800, 600),
            viewInsets: EdgeInsets.only(bottom: keyboard),
          ),
          child: ScreenEdges(
            edges: edges,
            child: Builder(
              builder: (context) {
                inside = MediaQuery.of(context);
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      ),
    );
    return inside;
  }

  testWidgets('pages keep clear of the home bar, not above a keyboard', (
    tester,
  ) async {
    const edges = EdgeInsets.only(top: 10, bottom: 34);
    expect((await seen(tester, edges)).padding, edges);
    final typing = await seen(tester, edges, keyboard: 300);
    expect(typing.padding, const EdgeInsets.only(top: 10));
    expect(typing.viewPadding, edges);
  });

  testWidgets('a sideways phone gives the page the room between its sides', (
    tester,
  ) async {
    final inside = await seen(
      tester,
      const EdgeInsets.fromLTRB(59, 0, 59, 21),
    );
    expect(inside.size, const Size(682, 600));
    expect(inside.padding, const EdgeInsets.only(bottom: 21));
    expect(tester.getRect(find.byType(SizedBox)).left, 59);
  });
}
