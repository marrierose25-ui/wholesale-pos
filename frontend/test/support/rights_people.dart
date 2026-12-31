// Five made-up people for the tests of who may do what. Never in the app.
import 'package:pos_core/pos_core.dart';

User _person(String name, List<String> permissions) => User(
  id: name.toLowerCase(),
  username: name,
  passwordHash: '',
  salt: '',
  role: 'CASHIER',
  permissions: permissions,
);

final abel = _person('Abel', ['pos', 'history', 'register']);
final dawit = _person('Dawit', [
  'pos', 'history', 'register', 'reports', //
  'giveaway:no', 'sale_lower:ask', 'sale_return:ask', 'rights:2',
]);
final musa = _person('Musa', [
  'warehouse', 'warehouse_fill', 'bulk_orders_take', 'pickups', //
  'inventory', 'purchased', 'list_delete:no', 'pickup_refund:ask',
  'item_price:no', 'item_delete:no', 'stock_lower:ask', 'store_edit:no',
  'purchase_lower:ask', 'rights:2',
]);
final hana = _person('Hana', [
  'customers:yes', 'customer_save:yes', 'customer_delete:yes', 'rights:2', //
]);
final sami = _person('Sami', [
  for (final page in kRightPages.keys)
    if (page != 'settings' && page != 'customers' && page != 'warehouse') page,
  ...kWarehouseTicks,
  for (final rule in kRightRules)
    if (!kWarehouseTicks.contains(rule.key)) '${rule.key}:yes',
  'rights:2',
]);
