/// Cloud tables in dependency order: a parent row must exist before anything
/// that points at it, so users land first and void requests last.
const List<String> kSyncTableOrder = [
  'users',
  'products',
  'product_images',
  'product_categories',
  'stores',
  'store_inventory',
  'stock_operations',
  'stocktake_lines',
  'picklists',
  'picklist_items',
  'shifts',
  // The receivables directory lands before sales: a pulled loan sale's
  // credit_customer_id must resolve to a local pos_customers row.
  'pos_customers',
  'sales',
  'sale_items',
  // ledger rows point at both sale and sale_item, so they land after
  // both parents. Payment allocations are sale children too.
  'sale_pickups',
  'sale_payments',
  // sale-edit ledger: revisions and payment deltas come after the
  // sale and its payments.
  'sale_revisions',
  'sale_payment_changes',
  // bulk orders: parents before children, right after the sale
  // children they mirror.
  'bulk_orders',
  'bulk_order_lines',
  'bulk_order_takes',
  'bulk_order_payments',
  'bulk_order_cancels',
  'faktur_cities',
  'bulk_customers',
  // Posted procurement documents land before stock_movements so their
  // PURCHASE_RECEIPT movements always find operation headers and stock.
  'direct_purchases',
  'direct_purchase_lines',
  // Edits of a purchase and the workers' pay ledger. Both were
  // served and applied like the rest.
  'purchase_revisions',
  'workers_pay_entries',
  'stock_movements',
  'inventory_sync_conflicts',
  'inventory_stock_adjustments',
  'cash_movements',
  // The append-only repayment ledger lands after cash_movements; its
  // pos_customer_id parent arrived before sales.
  'credit_repayments',
  'void_requests',
  'shop_profile',
  // The bought prices are not in this list: `CloudSyncPuller.pullNow`
  // asks for them only where an owner is signed in.
  'salesman_items',
  'salesman_customers',
  'salesman_sales',
  'salesman_payments',
  'salesman_returns',
  'salesman_adjustments',
  'action_requests',
];
