import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';

import 'core/backend/app_backend.dart';
import 'core/shell/phone_frame.dart';
import 'core/theme/data_kit/data_kit.dart';
import 'features/audit/audit_log_screen.dart';
import 'features/dashboard/sales_by_day_screen.dart';
import 'features/inventory/stock_operations_screen.dart';
import 'features/inventory/stores_screen.dart';
import 'features/users/user_management_screen.dart';

/// Pages that sit inside Inventory, Dashboard and Settings, one tap away
/// in the phone's side menu. The rights are the ones of the page they sit in.
List<PhoneShortcut> phoneShortcuts(
  BuildContext context, {
  required AppBackend backend,
  required User user,
  required VoidCallback onDataChanged,
}) {
  VoidCallback open(Widget Function() page) => () async {
    await Navigator.of(context)
        .push<void>(MaterialPageRoute<void>(builder: (_) => page()));
    onDataChanged();
  };
  final inventory = backend.inventory;
  final stock = backend.stockOperations;
  return [
    if (inventory != null && user.can('inventory')) ...[
      if (stock != null)
        PhoneShortcut(
          PhoneGroup.goods,
          CupertinoIcons.arrow_right_arrow_left,
          'Move stock',
          open(
            () => StockOperationsScreen(
              repository: stock,
              inventoryRepository: inventory,
              currentUser: user,
              onDataChanged: onDataChanged,
            ),
          ),
        ),
      PhoneShortcut(
        PhoneGroup.goods,
        CupertinoIcons.house,
        'Stores',
        open(
          () => StoresScreen(
            repository: inventory,
            canManagePosDeduction: user.mayDo('store_switches'),
            canEditStores: user.mayDo('store_edit'),
            currentUserId: user.id,
            onDataChanged: onDataChanged,
          ),
        ),
      ),
    ],
    if (user.can('history'))
      PhoneShortcut(
        PhoneGroup.people,
        CupertinoIcons.doc_text,
        'Sales history',
        open(
          () => SalesByDayScreen(
            saleRepository: backend.sales,
            currentUser: user,
            pickupRepository: backend.pickups,
            creditRepository: backend.credit,
            inventoryRepository: backend.posInventory,
            bulkOrders: backend.bulkOrders,
            onSaleVoided: onDataChanged,
            initialPeriod: DataPeriodPreset.today,
          ),
        ),
      ),
    if (user.can('users'))
      PhoneShortcut(
        PhoneGroup.shop,
        CupertinoIcons.person,
        'Users',
        open(
          () => UserManagementScreen(
            userRepository: backend.users,
            currentUser: user,
          ),
        ),
      ),
    if (user.can('audit'))
      PhoneShortcut(
        PhoneGroup.shop,
        CupertinoIcons.shield,
        'Audit log',
        open(
          () =>
              AuditLogScreen(saleRepository: backend.sales, currentUser: user),
        ),
      ),
  ];
}
