import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:wholesale_pos_app/features/customers/customers_screen.dart';
import 'package:wholesale_pos_app/features/inventory/stores_screen.dart';

import '../../support/rights_people.dart';

void main() {
  for (final width in [400.0, 1400.0]) {
    testWidgets('a hidden button is not there at $width', (tester) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final db = (await tester.runAsync(LocalDatabase.openInMemory))!;

      Future<void> show(Widget screen) async {
        await tester.pumpWidget(MaterialApp(key: UniqueKey(), home: screen));
        await tester.runAsync(() => Future<void>.delayed(
          const Duration(milliseconds: 200),
        ));
        await tester.pumpAndSettle();
      }

      Widget customers(List<String>? permissions) => CustomersScreen(
        creditRepository: SqfliteCreditRepository(db),
        currentUser: rightsPerson('Abel', permissions),
      );
      await show(customers(null));
      expect(find.text('New customer'), findsOneWidget);
      await show(customers(['pos', 'customer_save:no', 'rights:2']));
      expect(find.text('New customer'), findsNothing);

      Widget stores(bool canEdit) => StoresScreen(
        repository: SqfliteInventoryRepository(db),
        canEditStores: canEdit,
      );
      await show(stores(true));
      expect(find.text('New store'), findsOneWidget);
      await show(stores(false));
      expect(find.text('New store'), findsNothing);
      await tester.runAsync(db.close);
    });
  }
}
