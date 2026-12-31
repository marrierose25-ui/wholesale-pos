// Who may do what: the one table. The TypeScript and SQL copies are written
// from it by frontend/test/core/auth/rights_table_test.dart.
import 'entities/user.dart';

enum Right { yes, ask, no }

class RightRule {
  final String key;
  final String page;
  final String label;

  /// What someone without an entry of their own may do when they hold one of
  /// [todayTicks]. No ticks: only the owner.
  final Right today;
  final List<String> todayTicks;
  final bool canAsk;

  const RightRule(this.key, this.page, this.label, this.today, this.todayTicks,
      {this.canAsk = false});
}

/// Written with every save by an app that knows the entries.
const String kRightsMarker = 'rights:2';

/// These are ticks and actions at once: they never take a `key:value` entry.
const List<String> kWarehouseTicks = [
  'warehouse',
  'warehouse_fill',
  'bulk_orders_take',
];

const List<RightRule> kRightRules = [
  RightRule('price_change', 'pos', 'Change a price while selling', Right.yes, ['pos']),
  RightRule('sell_loan', 'pos', 'Sell on loan', Right.yes, ['pos']),
  RightRule('giveaway', 'pos', 'Give goods away for free', Right.yes, ['pos']),
  RightRule('customers', 'customers', 'See the Customers page (the switch of the page)', Right.yes, ['pos']),
  RightRule('customer_save', 'customers', 'Add and edit customers', Right.yes, ['pos']),
  RightRule('customer_delete', 'customers', 'Delete a customer', Right.no, []),
  RightRule('sale_edit', 'history', 'Edit a finished sale', Right.yes, ['pos']),
  RightRule('sale_lower', 'history', 'Make a finished sale smaller', Right.yes, ['pos'], canAsk: true),
  RightRule('sale_return', 'history', 'Return items', Right.yes, ['pos'], canAsk: true),
  RightRule('sale_void', 'history', 'Void a sale', Right.ask, ['pos', 'history', 'register_history'], canAsk: true),
  RightRule('cash_in', 'register', 'Cash in', Right.yes, ['register']),
  RightRule('cash_out', 'register', 'Cash out', Right.yes, ['register']),
  RightRule('cash_void', 'register', 'Void a cash in or out', Right.ask, ['register'], canAsk: true),
  RightRule('pay_workers', 'register', 'Pay the workers', Right.no, []),
  RightRule('faktur_release', 'bulk_orders', 'Release a faktur', Right.yes, ['bulk_orders']),
  RightRule('faktur_archive', 'bulk_orders', 'Save a faktur to history', Right.yes, ['bulk_orders']),
  RightRule('faktur_price', 'bulk_orders', 'Change prices on a faktur', Right.no, []),
  RightRule('faktur_edit_released', 'bulk_orders', 'Edit a faktur after Release', Right.no, []),
  RightRule('faktur_unrelease', 'bulk_orders', 'Take back a release', Right.no, []),
  RightRule('faktur_paid', 'bulk_orders', 'Mark a faktur paid', Right.no, []),
  RightRule('faktur_undo_paid', 'bulk_orders', 'Undo a faktur payment', Right.no, []),
  RightRule('faktur_cancel', 'bulk_orders', 'Cancel a faktur', Right.no, []),
  RightRule('faktur_rest_moved', 'bulk_orders', 'Mark the rest moved', Right.no, []),
  RightRule('faktur_customers', 'bulk_orders', 'Cities, customers and discounts', Right.no, []),
  RightRule('salesman_sell', 'salesman', 'Sell and release', Right.yes, ['salesman']),
  RightRule('salesman_paid', 'salesman', 'Mark a sale paid', Right.ask, ['salesman'], canAsk: true),
  RightRule('salesman_edit', 'salesman', 'Edit a sale', Right.no, []),
  RightRule('salesman_cancel', 'salesman', 'Cancel a sale', Right.no, []),
  RightRule('salesman_undo', 'salesman', 'Undo a payment, take goods back', Right.no, []),
  RightRule('salesman_items', 'salesman', 'Add, edit and adjust items', Right.no, []),
  RightRule('warehouse', 'warehouse', 'Make lists', Right.yes, ['warehouse']),
  RightRule('warehouse_fill', 'warehouse', 'Give from orders', Right.yes, ['warehouse_fill']),
  RightRule('bulk_orders_take', 'warehouse', 'Give Faktur and Salesman goods', Right.yes, ['bulk_orders_take']),
  RightRule('list_delete', 'warehouse', 'Delete entries and lists', Right.yes, ['warehouse', 'warehouse_fill']),
  RightRule('give_undo', 'warehouse', 'Undo a Give', Right.no, []),
  RightRule('pickup_give', 'pickups', 'Hand over goods', Right.yes, ['pickups']),
  RightRule('pickup_send', 'pickups', 'Send to a warehouse', Right.yes, ['pickups']),
  RightRule('pickup_refund', 'pickups', 'Refund ቀሪ እቃ', Right.yes, ['pickups'], canAsk: true),
  RightRule('pickup_swap', 'pickups', 'Swap an item', Right.no, []),
  RightRule('item_add', 'inventory', 'Add an item', Right.yes, ['inventory']),
  RightRule('item_edit', 'inventory', 'Edit names, units and photos', Right.yes, ['inventory']),
  RightRule('item_price', 'inventory', 'Change prices', Right.yes, ['inventory']),
  RightRule('item_delete', 'inventory', 'Delete and restore items', Right.yes, ['inventory']),
  RightRule('stock_raise', 'inventory', 'Add stock', Right.yes, ['inventory']),
  RightRule('stock_lower', 'inventory', 'Lower the stock', Right.yes, ['inventory'], canAsk: true),
  RightRule('stock_move', 'inventory', 'Move stock to another store', Right.yes, ['inventory']),
  RightRule('stocktake', 'inventory', 'Stocktake', Right.yes, ['inventory']),
  RightRule('store_edit', 'inventory', 'Add, rename and delete stores', Right.yes, ['inventory']),
  RightRule('store_switches', 'inventory', 'Choose if a store sells in POS and makes lists', Right.no, []),
  RightRule('conflicts', 'inventory', 'Solve stock conflicts', Right.no, []),
  RightRule('purchase_add', 'purchased', 'Add a purchase', Right.yes, ['inventory']),
  RightRule('purchase_edit', 'purchased', 'Edit a purchase', Right.yes, ['inventory']),
  RightRule('purchase_lower', 'purchased', 'Make a purchase smaller', Right.yes, ['inventory'], canAsk: true),
  RightRule('purchase_void', 'purchased', 'Void a purchase', Right.ask, ['inventory'], canAsk: true),
  RightRule('approve_requests', 'settings', 'Say yes or no to requests', Right.no, []),
  RightRule('shop_details', 'settings', 'Shop details', Right.no, []),
  RightRule('banks', 'settings', 'Add and edit banks', Right.no, []),
  RightRule('backup', 'settings', 'Save a backup', Right.no, []),
  RightRule('refused_drop', 'settings', 'Throw away a refused sale', Right.no, []),
];

/// Pages that have actions or a switch. `settings` has no switch.
const Map<String, List<String>> kRightPages = {
  'pos': ['pos'],
  'customers': [],
  'history': ['history'],
  'register': ['register'],
  'bulk_orders': ['bulk_orders'],
  'salesman': ['salesman'],
  'warehouse': kWarehouseTicks,
  'pickups': ['pickups'],
  'inventory': ['inventory'],
  'purchased': ['purchased'],
  'settings': [],
  'cost_profit': ['cost_profit'],
  'reports': ['reports'],
  'dashboard': ['dashboard'],
  'register_history': ['register_history'],
  'audit': ['audit'],
  'users': ['users'],
};

/// Page names as the Users page and the audit log say them, in the order of
/// the cards: the left column, then the right one.
const Map<String, String> kRightPageLabels = {
  'pos': 'POS',
  'customers': 'Customers',
  'history': 'Sales history',
  'register': 'Register',
  'bulk_orders': 'Faktur',
  'salesman': 'Salesman',
  'cost_profit': 'Cost prices and profit',
  'reports': 'Reports',
  'dashboard': 'Dashboard',
  'register_history': 'Register history',
  'audit': 'Audit log',
  'users': 'Users',
  'warehouse': 'Warehouse',
  'pickups': 'ቀሪ እቃ',
  'inventory': 'Inventory',
  'purchased': 'Purchased',
  'settings': 'Shop settings',
};

/// Whether the switch of [page] is on.
bool rightPageOn(User user, String page) => page == 'customers'
    ? may(user, 'customers') != Right.no
    : page == 'settings' || kRightPages[page]!.any(user.permissions.contains);

/// What the audit log says about a save. Empty: nothing changed.
List<String> rightsChanges(User before, User after) {
  String word(Right r) => '${r.name[0].toUpperCase()}${r.name.substring(1)}';
  final switched = {
    for (final page in kRightPages.keys)
      if (rightPageOn(before, page) != rightPageOn(after, page)) page,
  };
  return [
    for (final page in switched)
      '${kRightPageLabels[page]} page '
          '${rightPageOn(before, page) ? 'on to off' : 'off to on'}',
    for (final rule in kRightRules)
      if (rule.key != 'customers' &&
          !switched.contains(rule.page) &&
          may(before, rule.key) != may(after, rule.key))
        '${rule.label} ${word(may(before, rule.key))} to '
            '${word(may(after, rule.key))}',
  ];
}

final Map<String, RightRule> kRightRulesByKey = {
  for (final rule in kRightRules) rule.key: rule,
};

/// Whether [entry] is a `key:value` this app accepts, or [kRightsMarker].
bool isValidRightEntry(String entry) {
  if (entry == kRightsMarker) return true;
  final parts = entry.split(':');
  if (parts.length != 2) return false;
  final rule = kRightRulesByKey[parts[0]];
  if (rule == null || kWarehouseTicks.contains(rule.key)) return false;
  return parts[1] == 'yes' ||
      parts[1] == 'no' ||
      (parts[1] == 'ask' && rule.canAsk);
}

/// What [user] may do about [action]. An unknown action is a mistake in the
/// code, so it throws.
Right may(User user, String action) {
  final rule = kRightRulesByKey[action];
  if (rule == null) throw ArgumentError('Unknown action: $action');
  if (user.role == 'OWNER') return Right.yes;
  if (!user.isActive) return Right.no;
  final held = user.permissions;
  if (kWarehouseTicks.contains(action)) {
    return held.contains(action) ? Right.yes : Right.no;
  }
  if (rule.page == 'customers' &&
      action != 'customers' &&
      may(user, 'customers') != Right.yes) {
    return Right.no;
  }
  for (final value in Right.values) {
    if (!held.contains('$action:${value.name}')) continue;
    if (value == Right.ask && !rule.canAsk) continue;
    // `customers` pages are settled above; `settings` is always open.
    final pageOn =
        rule.page == 'customers' ||
        rule.page == 'settings' ||
        kRightPages[rule.page]!.any(held.contains);
    return pageOn ? value : Right.no;
  }
  return rule.todayTicks.any(held.contains) ? rule.today : Right.no;
}

/// Adding a customer also works from the till.
bool mayAddCustomer(User user) =>
    user.can('pos') || user.mayDo('customer_save');

// Which rights one save holds. The same rules as `requiredActions` in
// pos-api/shared/rights.ts; the caller reads the stored row.

/// A new sale. Giving goods away is only `giveaway`.
List<String> rightsOfSale({
  required bool giveaway,
  required bool loan,
  required bool priceChanged,
}) => giveaway
    ? ['giveaway']
    : [if (loan) 'sell_loan', if (priceChanged) 'price_change'];

/// One line of an edited sale: [quantity] in the smallest unit, [itemPrice]
/// the item's own price for that unit (null: nothing to compare with).
typedef EditedLine = ({
  String productId,
  int quantity,
  int price,
  int? itemPrice,
});

/// [before] and [after] are the money per way of paying, `LOAN` among them.
List<String> rightsOfSaleEdit({
  required bool isReturn,
  required int oldTotal,
  required int newTotal,
  required Map<String, int> oldQuantity,
  required Set<(String, int)> oldPrices,
  required List<EditedLine> lines,
  required Map<String, int> before,
  required Map<String, int> after,
}) {
  final keys = <String>{};
  final quantity = <String, int>{};
  for (final line in lines) {
    quantity[line.productId] =
        (quantity[line.productId] ?? 0) + line.quantity;
    if (oldPrices.contains((line.productId, line.price))) continue;
    if (oldQuantity.containsKey(line.productId)) keys.add('sale_edit');
    if (line.itemPrice != null && line.price != line.itemPrice) {
      keys.add('price_change');
    }
  }
  final lowered = isReturn ? 'sale_return' : 'sale_lower';
  if (newTotal < oldTotal ||
      oldQuantity.entries.any((e) => (quantity[e.key] ?? 0) < e.value)) {
    keys.add(lowered);
  }
  if (quantity.entries.any((e) => e.value > (oldQuantity[e.key] ?? 0))) {
    keys.add('sale_edit');
  }
  for (final method in {...before.keys, ...after.keys}) {
    final was = before[method] ?? 0, now = after[method] ?? 0;
    if (!isReturn && (now > was || (newTotal == oldTotal && now != was))) {
      keys.add('sale_edit');
    }
  }
  if ((after['LOAN'] ?? 0) > (before['LOAN'] ?? 0)) keys.add('sell_loan');
  return keys.isEmpty ? ['sale_edit'] : keys.toList();
}

/// A product save over the stored row. [priced], [named] and [activeChanged]
/// say what differs from it.
List<String> rightsOfProductSave({
  required bool isNew,
  required bool priced,
  required bool named,
  required bool activeChanged,
}) => isNew
    ? ['item_add']
    : [
        if (priced) 'item_price',
        if (named) 'item_edit',
        if (activeChanged) 'item_delete',
      ];

/// [changed]: the store or the note differs.
List<String> rightsOfPurchaseEdit({
  required Map<String, int> oldQuantity,
  required Map<String, int> newQuantity,
  required int oldTotal,
  required int newTotal,
  bool changed = false,
}) {
  final lower =
      newTotal < oldTotal ||
      oldQuantity.entries.any((e) => (newQuantity[e.key] ?? 0) < e.value);
  final edit =
      !lower ||
      changed ||
      newTotal > oldTotal ||
      newQuantity.entries.any((e) => e.value > (oldQuantity[e.key] ?? 0));
  return [if (lower) 'purchase_lower', if (edit) 'purchase_edit'];
}
