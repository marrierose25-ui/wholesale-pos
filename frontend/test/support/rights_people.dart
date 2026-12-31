import 'package:pos_core/pos_core.dart';

/// The made-up people of the rights tests. Never in the app.
const Map<String, List<String>> kRightsPeople = {
  'Abel': ['pos', 'history', 'register'],
  'Dawit': [
    'pos', 'history', 'register', 'reports',
    'giveaway:no', 'sale_lower:ask', 'sale_return:ask', 'rights:2',
  ],
  'Musa': [
    'warehouse', 'warehouse_fill', 'bulk_orders_take', 'pickups',
    'inventory', 'purchased',
    'list_delete:no', 'pickup_refund:ask', 'item_price:no', 'item_delete:no',
    'stock_lower:ask', 'store_edit:no', 'purchase_lower:ask', 'rights:2',
  ],
};

User rightsPerson(String name, [List<String>? permissions]) => User(
  id: name,
  username: name,
  passwordHash: '',
  salt: '',
  role: 'CASHIER',
  permissions: permissions ?? kRightsPeople[name]!,
);
