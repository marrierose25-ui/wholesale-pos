/// Translates any thrown error into a short, plain sentence a cashier can
/// read. Raw exception types, stack text, SQL and HTTP noise never reach the
/// screen.
const _networkMarkers = <String>[
  'SocketException',
  'TimeoutException',
  'ClientException',
  'HttpException',
  'HandshakeException',
  'Failed host lookup',
  'Connection refused',
  'Connection reset',
  'timed out',
  'Network is unreachable',
  'XMLHttpRequest error',
];

const _serverMarkers = <String>[
  'PostgrestException',
  'PostgREST',
  'CloudApiException',
  'statusCode',
  'status code',
  'HTTP 4',
  'HTTP 5',
];

const _databaseMarkers = <String>[
  'Sqflite',
  'DatabaseException',
  'sqlite',
  'SQLITE',
  'SQL',
];

/// SQLite, Android and Linux, Windows.
const _fullMarkers = <String>[
  'disk is full',
  'No space left on device',
  'There is not enough space on the disk',
];

const _plainTextBlockedMarkers = <String>[
  ..._networkMarkers,
  ..._serverMarkers,
  ..._databaseMarkers,
  'Error:',
  'Exception:',
  'Instance of',
  '#0',
  'at ',
  '{',
  '}',
  '(',
  ')',
  'null',
];

String friendlyError(Object error) {
  final raw = error.toString().trim();
  final type = error.runtimeType.toString();

  // 1. Strip the Dart "Exception: " prefix before matching.
  var message = raw;
  const exceptionPrefix = 'Exception: ';
  if (message.startsWith(exceptionPrefix)) {
    message = message.substring(exceptionPrefix.length).trim();
  }

  // 2. Known repository messages (exact match first).
  final exact = _exactMessages[message];
  if (exact != null) return exact;

  // 3. Known parameterised repository messages.
  final dynamic = _matchDynamic(message);
  if (dynamic != null) return dynamic;

  // 4. Network / transport failures.
  if (_isNetworkError(type, message)) {
    return 'Could not connect. Check the connection and try again.';
  }

  // 5. Server / HTTP / PostgREST failures.
  if (_isServerError(type, message)) {
    return 'Could not save. Check the connection and try again.';
  }

  // 6. Local database failures.
  if (_fullMarkers.any(raw.contains)) {
    return 'The storage of this device is full, so nothing was saved. '
        'Delete some photos or files, then try again.';
  }
  if (_isDatabaseError(type, message)) {
    return 'Something went wrong. Nothing was saved.';
  }

  // 7. Plain sentences are safe to show; technical text is not.
  if (_isPlainSentence(message)) return message;
  return 'Something went wrong. Nothing was saved.';
}

bool _isPlainSentence(String message) {
  if (message.isEmpty || message.length > 160) return false;
  if (message.contains('\n') || message.contains('\r')) return false;
  final first = message.codeUnitAt(0);
  if (first < 65 || first > 90) return false;

  final lowered = message.toLowerCase();
  for (final marker in _plainTextBlockedMarkers) {
    if (lowered.contains(marker.toLowerCase())) return false;
  }
  return true;
}

bool _isNetworkError(String type, String message) {
  for (final marker in _networkMarkers) {
    if (type.contains(marker) || message.contains(marker)) return true;
  }
  return false;
}

bool _isServerError(String type, String message) {
  for (final marker in _serverMarkers) {
    if (type.contains(marker) || message.contains(marker)) return true;
  }
  return false;
}

bool _isDatabaseError(String type, String message) {
  for (final marker in _databaseMarkers) {
    if (type.contains(marker) || message.contains(marker)) return true;
  }
  return false;
}

String? _matchDynamic(String message) {
  // "This account does not have access to <feature>."
  if (message.startsWith('This account does not have access to ')) {
    return 'Your account does not have access to this feature.';
  }
  // "Product not found or inactive: <id>"
  if (message.startsWith('Product not found or inactive')) {
    return 'One of the products is no longer available.';
  }
  // "Unknown unit for product: <id>"
  if (message.startsWith('Unknown unit for product')) {
    return 'That unit is not available for one of the products.';
  }
  // "Not enough stock in <store>." Keep the store name.
  if (message.startsWith('Not enough stock in ')) {
    return _isPlainSentence(message)
        ? message
        : 'There is not enough stock in that store.';
  }
  // "Repayment exceeds the outstanding balance of <amount>."
  if (message.startsWith('Repayment exceeds the outstanding balance of ')) {
    return 'That is more than the balance still owed.';
  }
  // "A saved name \"...\" already exists. Names must be unique."
  if (message.startsWith('A saved name ') &&
      message.contains('already exists')) {
    return 'That product name is already in use.';
  }
  // "A store named \"...\" already exists."
  if (message.startsWith('A store named ') &&
      message.contains('already exists')) {
    return 'A store with that name already exists.';
  }
  // "A product named \"...\" already exists."
  if (message.startsWith('A product named ') &&
      message.contains('already exists')) {
    return 'A product with that name already exists.';
  }
  // "Name must be N characters or fewer."
  if (message.startsWith('Name must be ') &&
      message.contains('characters or fewer')) {
    return 'Name is too long.';
  }
  // "Source must be N characters or fewer."
  if (message.startsWith('Source must be ') &&
      message.contains('characters or fewer')) {
    return 'Source is too long.';
  }
  // "Description must be N characters or fewer."
  if (message.startsWith('Description must be ') &&
      message.contains('characters or fewer')) {
    return 'Description is too long.';
  }
  // "Password must be at least N characters for a ... account."
  if (message.startsWith('Password must be at least ')) {
    final match = RegExp(r'at least (\d+)').firstMatch(message);
    final n = match?.group(1);
    return n == null
        ? 'That password is too short.'
        : 'Password must be at least $n characters.';
  }
  // "Too many failed attempts. Try again in N seconds."
  if (message.startsWith('Too many failed attempts')) {
    final match = RegExp(r'in (\d+)').firstMatch(message);
    final n = match?.group(1);
    return n == null
        ? 'Too many attempts. Try again in a moment.'
        : 'Too many attempts. Try again in $n seconds.';
  }
  // "This stocktake is <status> and cannot be confirmed."
  if (message.startsWith('This stocktake is ') &&
      message.endsWith('and cannot be confirmed.')) {
    return 'This stocktake can no longer be confirmed.';
  }
  // "Stock changed after the count for: <items>. Recount before confirming."
  if (message.startsWith('Stock changed after the count') ||
      message.startsWith('Stock changed since the count')) {
    return 'Stock changed since the count. Recount before confirming.';
  }
  return null;
}

/// Exact message → plain sentence. Every `throw Exception('…')` message a
/// user can hit in `backend/dart/pos_local_engine/lib/src/repositories/`
/// appears here (or in [_matchDynamic] when it carries a value).
const Map<String, String> _exactMessages = {
  // ---- Access / feature gate -------------------------------------------
  'User not found.': 'Your account could not be found. Sign in again.',
  'An active user is required.': 'Sign in again to continue.',
  'Only an active owner can do this.': 'Only the owner can do this.',

  // ---- Direct purchase --------------------------------------------------
  'A purchase needs at least one line.':
      'Add at least one item to the purchase.',
  'Unknown payment method.': 'Choose Cash or Bank.',
  'Purchase quantities must be positive.': 'Quantities must be more than zero.',
  'Purchase prices cannot be negative.': 'Prices cannot be negative.',
  'Purchase not found.': 'That purchase could not be found.',
  'Purchase id belongs to a different transaction.':
      'That purchase reference is already in use.',

  // ---- Bulk orders ------------------------------------------------------
  'Open a shift first: the cash moves through the drawer.':
      'Open the register first so the cash goes through the drawer.',
  'Faktur not found.': 'That faktur could not be found.',
  'Customer not found.': 'That customer could not be found.',
  'A faktur needs at least one item.':
      'Add at least one item to the faktur.',
  'Only the owner can reduce a cancellation.':
      'Only the owner can reduce a cancellation.',
  'Cancel the line instead of deleting it.':
      'Cancel the line instead of deleting it.',
  'A taken line cannot be deleted.':
      'Items were already taken on this line, so it cannot be deleted.',
  'Line quantity must be positive.': 'Quantity must be more than zero.',
  'Only an open order can be checked.': 'Only an open order can be checked.',
  'The order is already checked.': 'This order is already checked.',
  'Refund the payments before unchecking.':
      'Refund the payments before unchecking the order.',
  'Faktur line not found.': 'That order line could not be found.',
  'The line was cancelled.': 'This line was cancelled.',
  'Only an open order can change takes.':
      'Only an open order can change what was taken.',
  'Release the order before marking items taken.':
      'Release the order before marking items taken.',
  'Quantity exceeds what is left to take.':
      'That is more than what is left to take.',
  'Quantity exceeds what was taken.': 'That is more than what was taken.',
  // The server says it so, when another device was first.
  'Take exceeds the untaken quantity.':
      'That is more than what is left to take.',
  'Return exceeds the taken quantity.': 'That is more than what was taken.',
  'Quantity must be positive.': 'Quantity must be more than zero.',
  'Enter a payment amount greater than zero.':
      'Enter a payment amount more than zero.',
  'Only an open order can be paid.': 'Only an open order can be paid.',
  'Only an open order can be cancelled.':
      'Only an open order can be cancelled.',
  'Cancellation exceeds the untaken quantity.':
      'That is more than what is still waiting.',
  'Nothing to cancel on this order.':
      'There is nothing left to cancel on this order.',

  // ---- Credit / customers ----------------------------------------------
  'Customer name is required.': 'Enter the customer name.',
  'Only an active owner can remove a customer.':
      'Only the owner can remove a customer.',
  'This customer still owes money. Settle the balance first.':
      'This customer still owes money. Settle the balance first.',
  'Enter a repayment amount greater than zero.':
      'Enter a repayment amount more than zero.',
  'Shift not found.': 'No open register was found.',
  'Open the register before taking cash.':
      'Open the register before taking cash.',

  // ---- Products ---------------------------------------------------------
  'Product not found.': 'That product could not be found.',

  // ---- Register / shifts ------------------------------------------------
  'Opening cash cannot be negative.': 'Opening cash cannot be negative.',
  'A shift is already open': 'A register shift is already open.',
  'Movement amount must be positive.': 'Amount must be more than zero.',
  'Invalid cash movement type.': 'Choose Credit or Debit.',
  'A reason is required.': 'Enter a reason.',
  'Proof photo is too large (limit ~150 KB).':
      'That photo is too large. Choose a smaller one.',
  'Cash movement requires an open shift.': 'Open the register first.',
  'Closing cash cannot be negative.': 'Closing cash cannot be negative.',
  'Shift is no longer open.': 'This register shift is already closed.',

  // ---- Picklists / warehouse -------------------------------------------
  'A customer name is required.': 'Enter the customer name.',
  'A picklist needs at least one item.': 'Add at least one item to the list.',
  'Every item needs a product name.': 'Every item needs a product name.',
  'Picklist not found.': 'That list could not be found.',
  'A completed picklist can no longer be edited.':
      'This list is completed and can no longer be edited.',
  'Requested quantity must be a positive whole number.':
      'Quantity must be a whole number more than zero.',
  'Item not found.': 'That item could not be found.',
  'Price cannot be negative.': 'Price cannot be negative.',
  'Price is too large for that quantity.':
      'The price is too large for that quantity.',
  'This line was already collected; record a cancellation instead.':
      'This line was already collected. Record a cancellation instead.',
  'Pickup exceeds the waiting quantity.':
      'That is more than what is still waiting.',

  // ---- Stock posting / operations --------------------------------------
  'Product is not stocked in the selected store.':
      'This product is not stocked in the selected store.',
  'The selected store no longer exists.':
      'The selected store no longer exists.',
  'Insufficient stock for this operation.':
      'There is not enough stock for this operation.',
  'Stock operation not found.': 'That stock operation could not be found.',
  'Adjustment quantity cannot be zero.': 'Enter a quantity that is not zero.',
  'Transfer quantity must be positive.': 'Quantity must be more than zero.',
  'Source and destination stores must differ.': 'Choose two different stores.',
  'A stocktake needs at least one counted product.':
      'Count at least one product.',
  'Counted quantities cannot be negative.':
      'Counted quantities cannot be negative.',
  'Only a stocktake can be confirmed this way.':
      'Only a stocktake can be confirmed.',
  'Only a stocktake can be cancelled this way.':
      'Only a stocktake can be cancelled.',
  'Only a draft stocktake can be cancelled.':
      'Only a draft stocktake can be cancelled.',

  'A name is required.': 'Enter a name.',
  'Person not found.': 'That person could not be found.',
  'Person is already in the recycle bin.':
      'That person is already in the recycle bin.',
  'Person is not in the recycle bin.': 'That person is not in the recycle bin.',
  'Move the person to the recycle bin first.':
      'Move the person to the recycle bin first.',
  'A source is required (e.g., a bank name).': 'Enter a source.',
  'Payment method must be CASH or BANK.': 'Choose Cash or Bank.',
  'The amount must be greater than zero.': 'Amount must be more than zero.',
  'Entry not found.': 'That entry could not be found.',
  'Only pending entries can be edited.': 'Only pending entries can be edited.',
  'Entry is already completed.': 'This entry is already completed.',
  'Entry is no longer pending.': 'This entry is no longer pending.',
  'Entry is already deleted.': 'This entry is already deleted.',
  'Invalid status filter.': 'That filter is not available.',
  'Open the register before completing a cash collection.':
      'Open the register before completing a cash collection.',
  'This completed cash collection does not have exactly one linked deposit. Reconcile its cash movement before deleting it.': 'This cash collection has no matching deposit. Reconcile the cash movement first.',
  'The linked cash deposit amount does not match this collection. Reconcile the cash movement before deleting it.': 'The linked deposit does not match this collection. Reconcile the cash movement first.',
  'This cash collection already has a linked withdrawal. Reconcile the cash movement before deleting it again.': 'This cash collection already has a linked withdrawal. Reconcile the cash movement first.',
  'Open the register before deleting a completed cash collection so its deposit can be reversed.':
      'Open the register before deleting a completed cash collection.',

  // ---- Purchase receipts ------------------------------------------------
  'A receipt needs at least one line.': 'Add at least one item to the receipt.',
  'Receipt id belongs to a different order.':
      'That receipt reference belongs to another order.',
  'Receipt quantities must be positive.': 'Quantities must be more than zero.',
  'Duplicate order line in receipt.': 'Each order line can only appear once.',
  'Order line does not belong to this order.':
      'One of the lines does not belong to this order.',
  'Receipt exceeds the outstanding quantity.':
      'That is more than the quantity still outstanding.',
  'Receipt exceeds the outstanding quantity on a line.':
      'That is more than the quantity still outstanding.',
  'Receipt not found.': 'That receipt could not be found.',
  'Purchase order not found.': 'That purchase order could not be found.',
  'This order cannot receive stock.': 'This order cannot receive stock.',
  'This order is already fully received.':
      'This order is already fully received.',
  'Receiving into a different store requires an override reason.':
      'Enter a reason for receiving into a different store.',

  // ---- Users ------------------------------------------------------------
  'That name is reserved for the demo account.':
      'That name is reserved for the demo account.',
  'An owner account already exists.': 'An owner account already exists.',
  'Invalid role.': 'Choose a valid role.',
  'Username is already taken.': 'That username is already taken.',
  'Owner accounts bypass feature permissions.':
      'Owner accounts have all permissions.',
  'Only an active owner can change a phone number.':
      'Only the owner can change a phone number.',
  'The demo account keeps its demo login.':
      'The demo account keeps its demo login.',
  'That phone number is already in use.':
      'That phone number is already in use.',
  'Current password is incorrect.': 'The current password is incorrect.',
  'Only an active owner can reset a password.':
      'Only the owner can reset a password.',
  'You cannot deactivate your own account.':
      'You cannot deactivate your own account.',
  'Only an active owner can change user status.':
      'Only the owner can change user status.',
  'The demo account cannot be deactivated.':
      'The demo account cannot be deactivated.',
  'At least one active owner is required.':
      'At least one active owner is required.',
  'You cannot delete your own account.': 'You cannot delete your own account.',
  'Only an active owner can delete an account.':
      'Only the owner can delete an account.',
  'The demo account cannot be deleted.': 'The demo account cannot be deleted.',
  'Deactivate the account before deleting it.':
      'Deactivate the account before deleting it.',

  // ---- Pickups / collect-later -----------------------------------------
  'Open a shift first: the refund comes from the drawer.':
      'Open the register first so the refund can come from the drawer.',
  'Waiting sale not found.': 'That waiting order could not be found.',
  'Sale line not found.': 'That sale line could not be found.',
  'Pickup quantity must be positive.': 'Quantity must be more than zero.',
  'Invalid refund method.': 'Choose Cash or Bank for the refund.',
  'Cancellation exceeds the waiting quantity.':
      'That is more than what is still waiting.',
  'A loan refund needs the sale customer.':
      'This refund needs the customer on the sale.',
  'A swap replacement must be collect-later.':
      'The replacement must be a ቀሪ እቃ sale.',
  'A swap must keep the same customer.':
      'Keep the same customer for the replacement.',
  'A swap replacement uses the caller’s open shift.':
      'The replacement uses your open register shift.',
  'Enter a quantity to send.': 'Enter a quantity.',
  'Choose a warehouse store.': 'Choose a warehouse store.',
  'Send quantity must be positive.': 'Quantity must be more than zero.',
  'Send exceeds the free waiting quantity.':
      'That is more than the free waiting quantity.',
  'The loan tender on this sale cannot cover the refund. Cancel with CASH or BANK instead.': 'The loan on this sale cannot cover the refund. Use Cash or Bank instead.',
  'The customer owes less than the refund. Cancel with CASH or BANK instead.':
      'The customer owes less than the refund. Use Cash or Bank instead.',

  // ---- Shop profile -----------------------------------------------------
  'Only an active owner can change shop details.':
      'Only the owner can change shop details.',

  // ---- Inventory / stores ----------------------------------------------
  'Owner authorization is required to change a store POS setting.':
      'Only the owner can change a store POS setting.',
  'This store still has stock. Remove all inventory before deleting it.':
      'This store still has stock. Remove all inventory before deleting it.',
  'A store name is required.': 'Enter the store name.',
  'Only an active owner can classify a POS store.':
      'Only the owner can change a POS store.',
  'Store not found.': 'That store could not be found.',
  'A product name is required.': 'Enter the product name.',
  'A unit is required.': 'Choose a unit.',
  'Prices cannot be negative.': 'Prices cannot be negative.',
  'Quantities cannot be negative.': 'Quantities cannot be negative.',
  'Product image is too large.':
      'That image is too large. Choose a smaller one.',
  'On-hand quantity cannot be negative.': 'Stock cannot be negative.',
  'Store inventory row not found.': 'That stock record could not be found.',

  // ---- Purchase orders / suppliers -------------------------------------
  'Only draft orders can be edited.': 'Only draft orders can be edited.',
  'Only draft orders can be submitted.': 'Only draft orders can be submitted.',
  'Cannot submit an order with no lines.':
      'Add at least one item before submitting.',
  'This order cannot be cancelled.': 'This order cannot be cancelled.',
  'A purchase order needs at least one line.':
      'Add at least one item to the order.',
  'Ordered quantities must be positive.': 'Quantities must be more than zero.',
  'Unit costs cannot be negative.': 'Unit costs cannot be negative.',
  'Duplicate product on the order.': 'Each product can only appear once.',
  'Supplier not found.': 'That supplier could not be found.',
  'Archived suppliers cannot take new orders.':
      'Archived suppliers cannot take new orders.',
  'Supplier name is required.': 'Enter the supplier name.',
  'A supplier with that name already exists.':
      'A supplier with that name already exists.',
  'Archived suppliers cannot be edited.':
      'Archived suppliers cannot be edited.',

  // ---- Reporting --------------------------------------------------------
  'This account does not have access to cost_profit.':
      'Your account cannot see costs and profit.',

  // ---- Sales / voids ----------------------------------------------------
  'Sale requires an open register shift.':
      'Open the register before making a sale.',
  'Sale contains invalid totals or payment method.':
      'The sale totals or payment method are not valid.',
  'Sale totals do not match the line items or payment.':
      'The sale totals do not match the items or payment.',
  'A mixed sale needs at least one payment row.': 'Add at least one payment.',
  'A loan sale needs a customer.': 'Choose a customer for a loan sale.',
  'A loan sale needs an existing customer.':
      'Choose a saved customer for a loan sale.',
  'A credit sale needs a customer.': 'Choose a customer for a loan sale.',
  'A credit sale needs an existing customer.':
      'Choose a saved customer for a loan sale.',
  'Pick a saved customer to leave money on credit.':
      'Choose a saved customer for a loan sale.',
  'Pick a saved customer to leave money on loan.':
      'Choose a saved customer for a loan sale.',
  'Sale contains an invalid line item.': 'One of the sale items is not valid.',
  'A line item total is too large.': 'A line total is too large.',
  'Sale contains an invalid payment.': 'One of the payments is not valid.',
  'Sale payments do not match the sale total.':
      'The payments do not add up to the sale total.',
  'Insufficient stock in the selected store.':
      'There is not enough stock in the selected store.',
  'A void reason of 1 to 240 characters is required.':
      'Enter a reason (up to 240 characters).',
  'Sale not found': 'That sale could not be found.',
  'Sale is already voided': 'This sale is already voided.',
  'Only an active owner can void a sale.': 'Only the owner can void a sale.',
  'Sale is no longer voidable': 'This sale can no longer be voided.',
  'Only a completed sale can be flagged for voiding.':
      'Only a completed sale can be sent for voiding.',
  'A void request is already pending for this sale.':
      'A void request is already waiting for this sale.',
  'Only an owner can view pending void requests.':
      'Only the owner can view void requests.',
  'Only an active owner can approve a void request.':
      'Only the owner can approve a void request.',
  'Void request not found': 'That void request could not be found.',
  'This void request has already been decided.':
      'This void request was already decided.',
  'Only an active owner can reject a void request.':
      'Only the owner can reject a void request.',
  'Take now must be between 0 and the line quantity.':
      'Take now must be between zero and the ordered quantity.',
  'Inventory-linked sale lines require a product, selected store, and positive quantity.':
      'Each item needs a product, a store and a quantity more than zero.',
  'A line total does not match its unit price and quantity.':
      'A line total does not match its price and quantity.',
  'Open a shift first: the refund is paid out of the cash drawer.':
      'Open the register first so the refund can be paid from the drawer.',
  'The selected product is not available for direct sale in this store.':
      'This product cannot be sold directly from the selected store.',
  'The original stock row is missing; void was rolled back.':
      'Stock could not be restored, so the void was cancelled.',
};
