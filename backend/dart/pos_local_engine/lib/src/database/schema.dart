/// Every table, index and trigger of the device database, version 1.
///
/// A change goes in two places: here for new installs, and in an `onUpgrade`
/// step of `LocalDatabase` for the devices that already have data.
const schema = <String>[
  // People and devices.
  '''
CREATE TABLE users (
  id TEXT PRIMARY KEY,
  username TEXT UNIQUE NOT NULL,
  password_hash TEXT NOT NULL,
  salt TEXT NOT NULL,
  cloud_pw_hash TEXT,
  cloud_pw_salt TEXT,
  role TEXT NOT NULL,
  is_active INTEGER NOT NULL DEFAULT 1,
  permissions TEXT NOT NULL DEFAULT '[]',
  is_demo INTEGER NOT NULL DEFAULT 0,
  deleted_at TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT
)
''',
  '''
CREATE TABLE devices (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  platform TEXT NOT NULL,
  license_key TEXT,
  last_sync_at TEXT
)
''',
  '''
CREATE TABLE settings (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
)
''',
  '''
CREATE TABLE counters (
  name TEXT PRIMARY KEY,
  value INTEGER NOT NULL
)
''',
  '''
CREATE TABLE audit_logs (
  id TEXT PRIMARY KEY,
  user_id TEXT,
  action TEXT NOT NULL,
  details TEXT,
  created_at TEXT NOT NULL
)
''',
  'CREATE INDEX audit_logs_created_at ON audit_logs(created_at)',
  '''
CREATE TABLE shop_profile (
  id TEXT PRIMARY KEY CHECK (id = 'shop'),
  name TEXT,
  phone TEXT,
  address TEXT,
  tin TEXT,
  footer_note TEXT,
  logo_base64 TEXT,
  banks TEXT,
  updated_at TEXT NOT NULL,
  updated_by TEXT
)
''',

  // Items and stores.
  '''
CREATE TABLE product_categories (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  archived INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
)
''',
  '''
CREATE TABLE products (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  code TEXT UNIQUE NOT NULL,
  category TEXT,
  unit TEXT NOT NULL,
  selling_price_minor_units INTEGER NOT NULL,
  bought_price_minor_units INTEGER NOT NULL DEFAULT 0,
  workers_price_minor_units INTEGER NOT NULL DEFAULT 0
    CHECK (workers_price_minor_units >= 0),
  weight_text TEXT,
  description_text TEXT,
  image_id TEXT,
  pack_units_json TEXT,
  is_active INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  avg_cost_mm INTEGER,
  discount_price_minor_units INTEGER
)
''',
  '''
CREATE TABLE product_images (
  product_id TEXT NOT NULL,
  image_id TEXT NOT NULL,
  sort_order INTEGER NOT NULL DEFAULT 0,
  jpeg_bytes BLOB NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT,
  PRIMARY KEY (product_id, image_id),
  FOREIGN KEY(product_id) REFERENCES products(id) ON DELETE CASCADE
)
''',
  '''
CREATE TABLE stores (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  code TEXT UNIQUE,
  pos_direct_deduction INTEGER NOT NULL DEFAULT 0
    CHECK (pos_direct_deduction IN (0, 1)),
  auto_picklist INTEGER NOT NULL DEFAULT 0 CHECK (auto_picklist IN (0, 1)),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT
)
''',
  '''
CREATE UNIQUE INDEX stores_name_unique
  ON stores(LOWER(TRIM(name))) WHERE deleted_at IS NULL
''',
  '''
CREATE INDEX stores_pos_direct_deduction
  ON stores(id) WHERE deleted_at IS NULL AND pos_direct_deduction = 1
''',
  '''
CREATE TABLE store_inventory (
  id TEXT PRIMARY KEY,
  store_id TEXT NOT NULL,
  product_id TEXT NOT NULL,
  on_hand_milliunits INTEGER NOT NULL DEFAULT 0,
  cloud_on_hand_milliunits INTEGER NOT NULL DEFAULT 0,
  reorder_milliunits INTEGER NOT NULL DEFAULT 0,
  movement_sync_seq INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT,
  FOREIGN KEY(store_id) REFERENCES stores(id),
  FOREIGN KEY(product_id) REFERENCES products(id)
)
''',
  '''
CREATE UNIQUE INDEX store_inventory_pair
  ON store_inventory(store_id, product_id) WHERE deleted_at IS NULL
''',
  'CREATE INDEX store_inventory_store_id ON store_inventory(store_id)',
  'CREATE INDEX store_inventory_product_id ON store_inventory(product_id)',
  '''
CREATE TRIGGER store_inventory_nonneg_insert
  BEFORE INSERT ON store_inventory
  WHEN NEW.on_hand_milliunits < 0
  BEGIN
    SELECT RAISE(ABORT, 'Store inventory cannot be negative.');
  END
''',
  '''
CREATE TRIGGER store_inventory_nonneg_update
  BEFORE UPDATE OF on_hand_milliunits ON store_inventory
  WHEN NEW.on_hand_milliunits < 0
  BEGIN
    SELECT RAISE(ABORT, 'Store inventory cannot be negative.');
  END
''',

  // Customers.
  '''
CREATE TABLE pos_customers (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  phone TEXT,
  customer_no INTEGER,
  notes TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT,
  deleted_at TEXT
)
''',
  '''
CREATE TABLE credit_repayments (
  id TEXT PRIMARY KEY,
  customer_id TEXT NOT NULL,
  cash_minor_units INTEGER NOT NULL DEFAULT 0,
  bank_minor_units INTEGER NOT NULL DEFAULT 0,
  note TEXT,
  shift_id TEXT,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  FOREIGN KEY(customer_id) REFERENCES pos_customers(id),
  FOREIGN KEY(shift_id) REFERENCES shifts(id),
  FOREIGN KEY(created_by) REFERENCES users(id),
  CHECK (
    (cash_minor_units >= 0 AND bank_minor_units >= 0
      AND cash_minor_units + bank_minor_units > 0)
    OR (id LIKE 'refund:%' AND cash_minor_units <= 0
      AND bank_minor_units <= 0
      AND cash_minor_units + bank_minor_units < 0)
  )
)
''',
  '''
CREATE INDEX credit_repayments_customer_id
  ON credit_repayments(customer_id)
''',

  // The drawer.
  '''
CREATE TABLE shifts (
  id TEXT PRIMARY KEY,
  cashier_id TEXT NOT NULL,
  opening_cash_minor_units INTEGER NOT NULL,
  closing_cash_minor_units INTEGER,
  expected_cash_minor_units INTEGER,
  status TEXT NOT NULL,
  opened_at TEXT NOT NULL,
  closed_at TEXT
)
''',
  '''
CREATE UNIQUE INDEX one_open_shift
  ON shifts(status) WHERE status = 'OPEN'
''',
  '''
CREATE TRIGGER prevent_second_open_shift_insert
  BEFORE INSERT ON shifts WHEN NEW.status = 'OPEN'
  AND EXISTS (SELECT 1 FROM shifts WHERE status = 'OPEN')
  BEGIN SELECT RAISE(ABORT, 'A shift is already open'); END
''',
  '''
CREATE TRIGGER prevent_second_open_shift_update
  BEFORE UPDATE OF status ON shifts WHEN NEW.status = 'OPEN'
  AND EXISTS (SELECT 1 FROM shifts WHERE status = 'OPEN' AND id != NEW.id)
  BEGIN SELECT RAISE(ABORT, 'A shift is already open'); END
''',
  '''
CREATE TRIGGER shifts_cashier_must_exist_insert
  BEFORE INSERT ON shifts WHEN NEW.cashier_id != ''
  AND NOT EXISTS (SELECT 1 FROM users WHERE id = NEW.cashier_id)
  BEGIN SELECT RAISE(ABORT, 'shifts.cashier_id must reference a known user'); END
''',
  '''
CREATE TRIGGER shifts_cashier_must_exist_update
  BEFORE UPDATE OF cashier_id ON shifts WHEN NEW.cashier_id != ''
  AND NOT EXISTS (SELECT 1 FROM users WHERE id = NEW.cashier_id)
  BEGIN SELECT RAISE(ABORT, 'shifts.cashier_id must reference a known user'); END
''',
  '''
CREATE TABLE cash_movements (
  id TEXT PRIMARY KEY,
  shift_id TEXT NOT NULL,
  type TEXT NOT NULL,
  amount_minor_units INTEGER NOT NULL,
  reason TEXT,
  created_at TEXT NOT NULL,
  user_id TEXT,
  photo TEXT,
  void_status TEXT
    CHECK (void_status IN ('PENDING', 'APPROVED', 'REJECTED')),
  void_reason TEXT,
  void_requested_by TEXT,
  void_requested_at TEXT,
  voided_by TEXT,
  voided_at TEXT,
  purpose TEXT,
  FOREIGN KEY(shift_id) REFERENCES shifts(id),
  FOREIGN KEY(user_id) REFERENCES users(id)
)
''',
  'CREATE INDEX cash_movements_shift_id ON cash_movements(shift_id)',
  '''
CREATE TABLE cash_movement_photos (
  movement_id TEXT PRIMARY KEY,
  jpeg_bytes BLOB NOT NULL,
  created_at TEXT NOT NULL,
  FOREIGN KEY(movement_id) REFERENCES cash_movements(id) ON DELETE CASCADE
)
''',

  // Sales.
  '''
CREATE TABLE sales (
  id TEXT PRIMARY KEY,
  receipt_number TEXT UNIQUE NOT NULL,
  cashier_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  shift_id TEXT NOT NULL,
  customer_name TEXT,
  customer_id TEXT,
  payment_method TEXT NOT NULL DEFAULT 'CASH',
  subtotal_minor_units INTEGER NOT NULL,
  discount_minor_units INTEGER NOT NULL,
  total_minor_units INTEGER NOT NULL,
  amount_paid_minor_units INTEGER NOT NULL,
  change_minor_units INTEGER NOT NULL,
  status TEXT NOT NULL,
  void_reason TEXT,
  voided_at TEXT,
  voided_by TEXT,
  voided_shift_id TEXT,
  refund_cash_minor_units INTEGER NOT NULL DEFAULT 0
    CHECK (refund_cash_minor_units >= 0),
  refund_bank_minor_units INTEGER NOT NULL DEFAULT 0
    CHECK (refund_bank_minor_units >= 0),
  refund_bank_name TEXT,
  created_at TEXT NOT NULL,
  synced_at TEXT,
  collect_later INTEGER NOT NULL DEFAULT 0 CHECK (collect_later IN (0,1)),
  edited_at TEXT,
  edit_count INTEGER NOT NULL DEFAULT 0,
  FOREIGN KEY(cashier_id) REFERENCES users(id),
  FOREIGN KEY(device_id) REFERENCES devices(id),
  FOREIGN KEY(shift_id) REFERENCES shifts(id)
)
''',
  'CREATE INDEX sales_shift_id ON sales(shift_id)',
  'CREATE INDEX sales_created_at ON sales(created_at)',
  '''
CREATE TABLE sale_items (
  id TEXT PRIMARY KEY,
  sale_id TEXT NOT NULL,
  product_id TEXT NOT NULL,
  stock_store_id TEXT,
  product_name_snapshot TEXT NOT NULL,
  unit_price_snapshot_minor_units INTEGER NOT NULL,
  quantity_text TEXT NOT NULL,
  billing_quantity_milliunits INTEGER,
  unit_factor_milliunits INTEGER,
  line_discount_minor_units INTEGER NOT NULL DEFAULT 0,
  line_total_minor_units INTEGER NOT NULL,
  notes TEXT,
  unit_cost_mm INTEGER,
  FOREIGN KEY(sale_id) REFERENCES sales(id) ON DELETE CASCADE
)
''',
  'CREATE INDEX sale_items_sale_id ON sale_items(sale_id)',
  'CREATE INDEX sale_items_stock_store_id ON sale_items(stock_store_id)',
  '''
CREATE TABLE sale_payments (
  id TEXT PRIMARY KEY,
  sale_id TEXT NOT NULL,
  method TEXT NOT NULL CHECK (method IN ('CASH', 'BANK', 'LOAN')),
  amount_minor_units INTEGER NOT NULL CHECK (amount_minor_units > 0),
  bank_name TEXT,
  created_at TEXT NOT NULL,
  FOREIGN KEY(sale_id) REFERENCES sales(id) ON DELETE CASCADE
)
''',
  'CREATE INDEX sale_payments_sale_id ON sale_payments(sale_id)',
  '''
CREATE TABLE void_requests (
  id TEXT PRIMARY KEY,
  sale_id TEXT NOT NULL,
  requested_by TEXT NOT NULL,
  reason TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'PENDING',
  created_at TEXT NOT NULL,
  decided_by TEXT,
  decided_at TEXT,
  FOREIGN KEY(sale_id) REFERENCES sales(id),
  FOREIGN KEY(requested_by) REFERENCES users(id),
  FOREIGN KEY(decided_by) REFERENCES users(id)
)
''',
  'CREATE INDEX void_requests_sale_id ON void_requests(sale_id)',
  'CREATE INDEX void_requests_status ON void_requests(status)',
  '''
CREATE TABLE action_requests (
  id TEXT PRIMARY KEY,
  action TEXT NOT NULL,
  target_type TEXT NOT NULL,
  target_id TEXT NOT NULL,
  wanted TEXT,
  line TEXT NOT NULL,
  asked_by TEXT NOT NULL,
  asked_at TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'PENDING',
  decided_by TEXT,
  decided_at TEXT,
  note TEXT
)
''',
  'CREATE INDEX action_requests_target ON action_requests(target_id)',
  '''
CREATE TABLE sale_revisions (
  id TEXT PRIMARY KEY,
  sale_id TEXT NOT NULL,
  revision_no INTEGER NOT NULL,
  edited_by TEXT NOT NULL,
  edited_at TEXT NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('ITEMS', 'PAYMENTS', 'RETURN')),
  before_json TEXT NOT NULL,
  after_json TEXT NOT NULL,
  note TEXT,
  refund_cash_minor_units INTEGER NOT NULL DEFAULT 0
    CHECK (refund_cash_minor_units >= 0),
  refund_bank_minor_units INTEGER NOT NULL DEFAULT 0
    CHECK (refund_bank_minor_units >= 0),
  refund_bank_name TEXT,
  refund_shift_id TEXT,
  UNIQUE (sale_id, revision_no)
)
''',
  '''
CREATE TABLE sale_payment_changes (
  id TEXT PRIMARY KEY,
  sale_id TEXT NOT NULL,
  revision_id TEXT NOT NULL,
  method TEXT NOT NULL CHECK (method IN ('CASH', 'BANK', 'LOAN')),
  delta_minor_units INTEGER NOT NULL CHECK (delta_minor_units <> 0),
  created_at TEXT NOT NULL,
  user_id TEXT NOT NULL
)
''',
  '''
CREATE INDEX sale_payment_changes_sale_id
  ON sale_payment_changes(sale_id)
''',
  '''
CREATE TABLE sale_pickups (
  id TEXT PRIMARY KEY,
  sale_id TEXT NOT NULL,
  sale_item_id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('PICKUP', 'UNDO_PICKUP', 'CANCEL')),
  quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits >= 0),
  refund_minor_units INTEGER NOT NULL DEFAULT 0
    CHECK (refund_minor_units >= 0),
  refund_method TEXT CHECK (refund_method IN ('CASH', 'BANK', 'LOAN')),
  bank_name TEXT,
  shift_id TEXT,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  note TEXT,
  FOREIGN KEY(sale_id) REFERENCES sales(id) ON DELETE CASCADE,
  FOREIGN KEY(sale_item_id) REFERENCES sale_items(id) ON DELETE CASCADE,
  FOREIGN KEY(shift_id) REFERENCES shifts(id),
  CHECK (quantity_milliunits > 0
    OR (kind = 'CANCEL' AND refund_minor_units > 0))
)
''',
  'CREATE INDEX sale_pickups_sale_id ON sale_pickups(sale_id, created_at)',
  '''
CREATE INDEX sale_pickups_sale_item_id
  ON sale_pickups(sale_item_id, kind)
''',
  '''
CREATE TRIGGER sale_pickups_no_update
  BEFORE UPDATE ON sale_pickups
  BEGIN
    SELECT RAISE(ABORT, 'sale_pickups is append-only');
  END
''',
  '''
CREATE TRIGGER sale_pickups_no_delete
  BEFORE DELETE ON sale_pickups
  BEGIN
    SELECT RAISE(ABORT, 'sale_pickups is append-only');
  END
''',

  // Stock: every change is a movement.
  '''
CREATE TABLE stock_operations (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL
    CHECK (kind IN ('ADJUSTMENT', 'TRANSFER', 'STOCKTAKE', 'PURCHASE_RECEIPT')),
  status TEXT NOT NULL DEFAULT 'DRAFT'
    CHECK (status IN ('DRAFT', 'POSTED', 'CANCELLED')),
  store_id TEXT NOT NULL,
  to_store_id TEXT,
  notes TEXT,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  posted_at TEXT,
  source_kind TEXT,
  source_id TEXT,
  FOREIGN KEY(store_id) REFERENCES stores(id),
  FOREIGN KEY(to_store_id) REFERENCES stores(id),
  FOREIGN KEY(created_by) REFERENCES users(id)
)
''',
  '''
CREATE INDEX stock_operations_store
  ON stock_operations(store_id, created_at)
''',
  '''
CREATE TABLE stocktake_lines (
  operation_id TEXT NOT NULL,
  product_id TEXT NOT NULL,
  counted_milliunits INTEGER NOT NULL CHECK (counted_milliunits >= 0),
  system_milliunits INTEGER NOT NULL CHECK (system_milliunits >= 0),
  PRIMARY KEY (operation_id, product_id),
  FOREIGN KEY(operation_id) REFERENCES stock_operations(id),
  FOREIGN KEY(product_id) REFERENCES products(id)
)
''',
  'CREATE INDEX stocktake_lines_product ON stocktake_lines(product_id)',
  '''
CREATE TABLE stock_movements (
  id TEXT PRIMARY KEY,
  sale_id TEXT,
  sale_item_id TEXT,
  operation_id TEXT,
  kind TEXT NOT NULL CHECK (kind IN (
    'SALE_DEDUCTION', 'VOID_RESTORATION',
    'ADJUSTMENT_IN', 'ADJUSTMENT_OUT',
    'TRANSFER_OUT', 'TRANSFER_IN',
    'STOCKTAKE_IN', 'STOCKTAKE_OUT',
    'PURCHASE_RECEIPT', 'SALE_RETURN'
  )),
  store_id TEXT NOT NULL,
  product_id TEXT NOT NULL,
  quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
  occurred_at TEXT NOT NULL,
  created_at TEXT NOT NULL,
  created_by TEXT,
  cloud_seq INTEGER,
  status TEXT NOT NULL DEFAULT 'PENDING'
    CHECK (status IN ('PENDING', 'APPLIED', 'REJECTED')),
  unit_cost_mm INTEGER,
  FOREIGN KEY(sale_id) REFERENCES sales(id),
  FOREIGN KEY(sale_item_id) REFERENCES sale_items(id),
  FOREIGN KEY(operation_id) REFERENCES stock_operations(id),
  FOREIGN KEY(store_id) REFERENCES stores(id),
  FOREIGN KEY(product_id) REFERENCES products(id),
  FOREIGN KEY(created_by) REFERENCES users(id)
)
''',
  '''
CREATE UNIQUE INDEX stock_movements_sale_line_kind
  ON stock_movements(sale_item_id, kind)
''',
  'CREATE INDEX stock_movements_sale_id ON stock_movements(sale_id)',
  '''
CREATE INDEX stock_movements_operation_id
  ON stock_movements(operation_id)
''',
  '''
CREATE INDEX stock_movements_store_product
  ON stock_movements(store_id, product_id, cloud_seq)
''',
  '''
CREATE UNIQUE INDEX stock_movements_cloud_seq
  ON stock_movements(cloud_seq) WHERE cloud_seq IS NOT NULL
''',
  '''
CREATE TRIGGER stock_movements_sale_line_match_insert
  BEFORE INSERT ON stock_movements
  WHEN NEW.kind = 'SALE_DEDUCTION'
    AND NOT EXISTS (
    SELECT 1 FROM sale_items si
    WHERE si.id = NEW.sale_item_id
      AND si.sale_id = NEW.sale_id
      AND si.product_id = NEW.product_id
      AND si.stock_store_id = NEW.store_id
    )
  BEGIN
    SELECT RAISE(ABORT, 'Stock movement must match its original sale line.');
  END
''',
  '''
CREATE TRIGGER stock_movements_restore_requires_deduction
  BEFORE INSERT ON stock_movements
  WHEN NEW.kind = 'VOID_RESTORATION'
    AND NOT EXISTS (
    SELECT 1 FROM stock_movements deduction
    WHERE deduction.sale_item_id = NEW.sale_item_id
      AND deduction.kind = 'SALE_DEDUCTION'
      AND deduction.sale_id = NEW.sale_id
      AND deduction.store_id = NEW.store_id
      AND deduction.product_id = NEW.product_id
      AND (
        deduction.quantity_milliunits = NEW.quantity_milliunits
        OR deduction.quantity_milliunits = NEW.quantity_milliunits
          + COALESCE((
            SELECT SUM(c.quantity_milliunits) FROM sale_pickups c
            WHERE c.sale_item_id = NEW.sale_item_id
              AND c.kind = 'CANCEL'
          ), 0)
      )
  )
  BEGIN
    SELECT RAISE(ABORT, 'A void restoration requires its original deduction.');
  END
''',
  '''
CREATE TABLE inventory_sync_conflicts (
  id TEXT PRIMARY KEY,
  movement_id TEXT NOT NULL,
  sale_id TEXT NOT NULL,
  sale_item_id TEXT NOT NULL,
  kind TEXT NOT NULL
    CHECK (kind IN ('SALE_DEDUCTION', 'VOID_RESTORATION')),
  store_id TEXT NOT NULL,
  product_id TEXT NOT NULL,
  requested_milliunits INTEGER NOT NULL CHECK (requested_milliunits > 0),
  available_milliunits INTEGER,
  reason_code TEXT NOT NULL,
  details TEXT NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('OPEN', 'RESOLVED')),
  resolution_note TEXT,
  resolved_by TEXT,
  resolved_at TEXT,
  created_at TEXT NOT NULL,
  received_at TEXT NOT NULL,
  counted_on_hand_milliunits INTEGER
)
''',
  '''
CREATE INDEX inventory_sync_conflicts_store_product
  ON inventory_sync_conflicts(store_id, product_id, status)
''',
  '''
CREATE INDEX inventory_sync_conflicts_sale
  ON inventory_sync_conflicts(sale_id, status)
''',
  '''
CREATE TABLE inventory_stock_adjustments (
  id TEXT PRIMARY KEY,
  conflict_id TEXT NOT NULL UNIQUE,
  movement_id TEXT NOT NULL,
  sale_id TEXT NOT NULL,
  sale_item_id TEXT NOT NULL,
  store_id TEXT NOT NULL,
  product_id TEXT NOT NULL,
  previous_on_hand_milliunits INTEGER NOT NULL
    CHECK (previous_on_hand_milliunits >= 0),
  counted_on_hand_milliunits INTEGER NOT NULL
    CHECK (counted_on_hand_milliunits >= 0),
  adjustment_seq INTEGER NOT NULL UNIQUE CHECK (adjustment_seq > 0),
  resolution_note TEXT NOT NULL,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  received_at TEXT NOT NULL,
  FOREIGN KEY(conflict_id) REFERENCES inventory_sync_conflicts(id),
  FOREIGN KEY(movement_id) REFERENCES stock_movements(id),
  FOREIGN KEY(sale_id) REFERENCES sales(id),
  FOREIGN KEY(sale_item_id) REFERENCES sale_items(id),
  FOREIGN KEY(store_id) REFERENCES stores(id),
  FOREIGN KEY(product_id) REFERENCES products(id),
  FOREIGN KEY(created_by) REFERENCES users(id)
)
''',
  '''
CREATE INDEX inventory_stock_adjustments_store_product_seq
  ON inventory_stock_adjustments(store_id, product_id, adjustment_seq)
''',

  // Purchases.
  '''
CREATE TABLE direct_purchases (
  id TEXT PRIMARY KEY,
  store_id TEXT NOT NULL,
  payment_method TEXT NOT NULL
    CHECK (payment_method IN ('CASH', 'BANK', 'LOAN')),
  notes TEXT,
  status TEXT NOT NULL DEFAULT 'POSTED',
  purchased_by TEXT NOT NULL,
  purchased_at TEXT NOT NULL,
  created_at TEXT NOT NULL,
  edited_at TEXT,
  edit_count INTEGER NOT NULL DEFAULT 0,
  void_status TEXT,
  void_request_id TEXT,
  void_reason TEXT,
  void_requested_by TEXT,
  void_requested_at TEXT,
  void_decided_by TEXT,
  void_decided_at TEXT,
  FOREIGN KEY(store_id) REFERENCES stores(id),
  FOREIGN KEY(purchased_by) REFERENCES users(id)
)
''',
  '''
CREATE INDEX direct_purchases_store
  ON direct_purchases(store_id, purchased_at)
''',
  '''
CREATE TABLE direct_purchase_lines (
  id TEXT PRIMARY KEY,
  purchase_id TEXT NOT NULL,
  line_no INTEGER NOT NULL CHECK (line_no > 0),
  product_id TEXT NOT NULL,
  product_name TEXT NOT NULL,
  unit TEXT NOT NULL,
  quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
  unit_cost_minor_units INTEGER NOT NULL
    CHECK (unit_cost_minor_units >= 0),
  unit_factor_milliunits INTEGER,
  workers_price_minor_units INTEGER,
  FOREIGN KEY(purchase_id) REFERENCES direct_purchases(id),
  FOREIGN KEY(product_id) REFERENCES products(id)
)
''',
  '''
CREATE INDEX direct_purchase_lines_purchase
  ON direct_purchase_lines(purchase_id)
''',
  '''
CREATE TABLE purchase_revisions (
  id TEXT PRIMARY KEY,
  purchase_id TEXT NOT NULL,
  revision_no INTEGER NOT NULL,
  old_lines_json TEXT NOT NULL,
  new_lines_json TEXT NOT NULL,
  old_store_id TEXT,
  new_store_id TEXT,
  edited_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  UNIQUE (purchase_id, revision_no)
)
''',
  '''
CREATE TABLE suppliers (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL CHECK (length(TRIM(name)) > 0),
  contact_person TEXT,
  phone TEXT,
  email TEXT,
  address TEXT,
  notes TEXT,
  archived_at TEXT,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  FOREIGN KEY(created_by) REFERENCES users(id)
)
''',
  '''
CREATE UNIQUE INDEX suppliers_name_unique
  ON suppliers(LOWER(TRIM(name)))
''',
  '''
CREATE TABLE purchase_orders (
  id TEXT PRIMARY KEY,
  supplier_id TEXT NOT NULL,
  store_id TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'DRAFT' CHECK (status IN
    ('DRAFT', 'ORDERED', 'PARTIALLY_RECEIVED', 'FULLY_RECEIVED',
     'CANCELLED')),
  notes TEXT,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  submitted_at TEXT,
  cancelled_at TEXT,
  completed_at TEXT,
  FOREIGN KEY(supplier_id) REFERENCES suppliers(id),
  FOREIGN KEY(store_id) REFERENCES stores(id),
  FOREIGN KEY(created_by) REFERENCES users(id)
)
''',
  '''
CREATE INDEX purchase_orders_supplier
  ON purchase_orders(supplier_id, created_at)
''',
  '''
CREATE TABLE purchase_order_lines (
  id TEXT PRIMARY KEY,
  order_id TEXT NOT NULL,
  product_id TEXT NOT NULL,
  line_no INTEGER NOT NULL CHECK (line_no > 0),
  description TEXT,
  ordered_milliunits INTEGER NOT NULL CHECK (ordered_milliunits > 0),
  received_milliunits INTEGER NOT NULL DEFAULT 0
    CHECK (received_milliunits >= 0),
  unit_cost_minor_units INTEGER NOT NULL
    CHECK (unit_cost_minor_units >= 0),
  UNIQUE(order_id, product_id),
  CHECK (received_milliunits <= ordered_milliunits),
  FOREIGN KEY(order_id) REFERENCES purchase_orders(id),
  FOREIGN KEY(product_id) REFERENCES products(id)
)
''',
  '''
CREATE INDEX purchase_order_lines_order
  ON purchase_order_lines(order_id)
''',
  '''
CREATE TABLE purchase_receipts (
  id TEXT PRIMARY KEY,
  order_id TEXT NOT NULL,
  store_id TEXT NOT NULL,
  destination_override_reason TEXT,
  notes TEXT,
  received_by TEXT NOT NULL,
  received_at TEXT NOT NULL,
  created_at TEXT NOT NULL,
  FOREIGN KEY(order_id) REFERENCES purchase_orders(id),
  FOREIGN KEY(store_id) REFERENCES stores(id),
  FOREIGN KEY(received_by) REFERENCES users(id)
)
''',
  '''
CREATE INDEX purchase_receipts_order
  ON purchase_receipts(order_id, received_at)
''',
  '''
CREATE TABLE purchase_receipt_lines (
  id TEXT PRIMARY KEY,
  receipt_id TEXT NOT NULL,
  order_line_id TEXT NOT NULL,
  product_id TEXT NOT NULL,
  quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
  unit_cost_minor_units INTEGER NOT NULL
    CHECK (unit_cost_minor_units >= 0),
  UNIQUE(receipt_id, order_line_id),
  FOREIGN KEY(receipt_id) REFERENCES purchase_receipts(id),
  FOREIGN KEY(order_line_id) REFERENCES purchase_order_lines(id),
  FOREIGN KEY(product_id) REFERENCES products(id)
)
''',
  '''
CREATE INDEX purchase_receipt_lines_receipt
  ON purchase_receipt_lines(receipt_id)
''',

  // Workers' pay.
  '''
CREATE TABLE workers_pay_entries (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL CHECK (kind IN
    ('PURCHASE', 'PURCHASE_EDIT', 'BULK_LOAD', 'BULK_RETURN',
     'PAYOUT', 'PAYOUT_VOID')),
  source_id TEXT,
  amount_minor_units INTEGER NOT NULL,
  note TEXT,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL
)
''',
  '''
CREATE INDEX workers_pay_entries_created
  ON workers_pay_entries(created_at)
''',

  // Fakturs (called bulk orders in the code).
  '''
CREATE TABLE faktur_cities (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT
)
''',
  '''
CREATE UNIQUE INDEX faktur_cities_live_name
  ON faktur_cities(lower(name)) WHERE deleted_at IS NULL
''',
  '''
CREATE TABLE bulk_customers (
  id TEXT PRIMARY KEY,
  customer_id TEXT NOT NULL,
  added_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT,
  city_id TEXT,
  discount_on INTEGER NOT NULL DEFAULT 0
)
''',
  '''
CREATE UNIQUE INDEX bulk_customers_customer
  ON bulk_customers(customer_id) WHERE deleted_at IS NULL
''',
  '''
CREATE TABLE bulk_customer_prices (
  id TEXT PRIMARY KEY,
  customer_id TEXT NOT NULL,
  product_id TEXT NOT NULL,
  price_minor_units INTEGER NOT NULL CHECK (price_minor_units >= 0),
  updated_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT
)
''',
  '''
CREATE UNIQUE INDEX bulk_customer_prices_pair
  ON bulk_customer_prices(customer_id, product_id)
  WHERE deleted_at IS NULL
''',
  '''
CREATE TABLE bulk_orders (
  id TEXT PRIMARY KEY,
  order_no INTEGER,
  customer_id TEXT NOT NULL REFERENCES pos_customers(id),
  store_id TEXT NOT NULL REFERENCES stores(id),
  status TEXT NOT NULL DEFAULT 'OPEN'
    CHECK (status IN ('OPEN', 'CANCELLED')),
  note TEXT,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  checked_at TEXT,
  checked_by TEXT,
  released_at TEXT,
  released_by TEXT,
  cancelled_at TEXT,
  cancelled_by TEXT,
  paid_step_at TEXT,
  paid_step_by TEXT,
  front_balance_minor_units INTEGER NOT NULL DEFAULT 0,
  discount_on INTEGER NOT NULL DEFAULT 0,
  archived_at TEXT,
  archived_by TEXT,
  rest_moved_at TEXT,
  rest_moved_by TEXT
)
''',
  'CREATE INDEX bulk_orders_customer_id ON bulk_orders(customer_id)',
  '''
CREATE INDEX bulk_orders_status_checked
  ON bulk_orders(status, checked_at)
''',
  '''
CREATE TABLE bulk_order_lines (
  id TEXT PRIMARY KEY,
  order_id TEXT NOT NULL REFERENCES bulk_orders(id) ON DELETE CASCADE,
  line_no INTEGER NOT NULL,
  product_id TEXT NOT NULL REFERENCES products(id),
  product_name_snapshot TEXT NOT NULL,
  unit_label TEXT,
  unit_factor_milliunits INTEGER NOT NULL,
  quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
  list_price_minor_units INTEGER NOT NULL
    CHECK (list_price_minor_units >= 0),
  unit_price_minor_units INTEGER NOT NULL
    CHECK (unit_price_minor_units >= 0),
  workers_price_minor_units INTEGER NOT NULL DEFAULT 0
    CHECK (workers_price_minor_units >= 0),
  unit_cost_mm INTEGER,
  cancelled_milliunits INTEGER NOT NULL DEFAULT 0
    CHECK (cancelled_milliunits >= 0),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT
)
''',
  'CREATE INDEX bulk_order_lines_order_id ON bulk_order_lines(order_id)',
  '''
CREATE TABLE bulk_order_payments (
  id TEXT PRIMARY KEY,
  order_id TEXT NOT NULL REFERENCES bulk_orders(id),
  kind TEXT NOT NULL CHECK (kind IN ('PAYMENT', 'REFUND', 'UNDO')),
  method TEXT NOT NULL CHECK (method IN ('CASH', 'BANK')),
  amount_minor_units INTEGER NOT NULL CHECK (amount_minor_units > 0),
  bank_name TEXT,
  items_part_minor_units INTEGER NOT NULL
    CHECK (items_part_minor_units >= 0),
  workers_part_minor_units INTEGER NOT NULL
    CHECK (workers_part_minor_units >= 0),
  group_id TEXT,
  shift_id TEXT,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  CHECK (
    items_part_minor_units + workers_part_minor_units
      = amount_minor_units
    OR (kind = 'REFUND' AND items_part_minor_units
      + workers_part_minor_units < amount_minor_units)
  )
)
''',
  '''
CREATE INDEX bulk_order_payments_order_id
  ON bulk_order_payments(order_id)
''',
  '''
CREATE TRIGGER bulk_order_payments_no_update
  BEFORE UPDATE ON bulk_order_payments
  BEGIN
    SELECT RAISE(ABORT, 'bulk_order_payments is append-only');
  END
''',
  '''
CREATE TRIGGER bulk_order_payments_no_delete
  BEFORE DELETE ON bulk_order_payments
  BEGIN
    SELECT RAISE(ABORT, 'bulk_order_payments is append-only');
  END
''',
  '''
CREATE TABLE bulk_order_cancels (
  id TEXT PRIMARY KEY,
  order_id TEXT NOT NULL REFERENCES bulk_orders(id) ON DELETE CASCADE,
  line_id TEXT NOT NULL,
  group_id TEXT NOT NULL,
  quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
  was_pickup INTEGER NOT NULL CHECK (was_pickup IN (0, 1)),
  refund_method TEXT,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL
)
''',
  'CREATE INDEX bulk_order_cancels_order_id ON bulk_order_cancels(order_id)',
  '''
CREATE TRIGGER bulk_order_cancels_no_update
  BEFORE UPDATE ON bulk_order_cancels
  BEGIN
    SELECT RAISE(ABORT, 'bulk_order_cancels is append-only');
  END
''',
  '''
CREATE TRIGGER bulk_order_cancels_no_delete
  BEFORE DELETE ON bulk_order_cancels
  BEGIN
    SELECT RAISE(ABORT, 'bulk_order_cancels is append-only');
  END
''',
  '''
CREATE TABLE bulk_order_takes (
  id TEXT PRIMARY KEY,
  order_id TEXT NOT NULL REFERENCES bulk_orders(id),
  line_id TEXT NOT NULL REFERENCES bulk_order_lines(id),
  kind TEXT NOT NULL CHECK (kind IN ('TAKE', 'RETURN', 'LATER')),
  quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
  stock_operation_id TEXT,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL
)
''',
  'CREATE INDEX bulk_order_takes_line_id ON bulk_order_takes(line_id)',
  '''
CREATE TRIGGER bulk_order_takes_no_update
  BEFORE UPDATE ON bulk_order_takes
  BEGIN
    SELECT RAISE(ABORT, 'bulk_order_takes is append-only');
  END
''',
  '''
CREATE TRIGGER bulk_order_takes_no_delete
  BEFORE DELETE ON bulk_order_takes
  BEGIN
    SELECT RAISE(ABORT, 'bulk_order_takes is append-only');
  END
''',

  // Warehouse lists.
  '''
CREATE TABLE picklists (
  id TEXT PRIMARY KEY,
  customer_name TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'PENDING',
  created_by TEXT NOT NULL,
  sale_id TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT
)
''',
  'CREATE INDEX picklists_sale_id ON picklists(sale_id)',
  '''
CREATE TABLE picklist_items (
  id TEXT PRIMARY KEY,
  picklist_id TEXT NOT NULL,
  product_name TEXT NOT NULL,
  requested_qty INTEGER NOT NULL,
  taken_qty INTEGER NOT NULL DEFAULT 0,
  undone_qty INTEGER NOT NULL DEFAULT 0 CHECK (undone_qty >= 0),
  qty_scale INTEGER NOT NULL DEFAULT 1 CHECK (qty_scale IN (1, 1000)),
  unit TEXT,
  unit_price_minor_units INTEGER NOT NULL DEFAULT 0,
  line_total_minor_units INTEGER NOT NULL DEFAULT 0,
  pickup_milliunits INTEGER,
  pickup_store_id TEXT,
  updated_at TEXT NOT NULL,
  deleted_at TEXT,
  sale_item_id TEXT,
  FOREIGN KEY(picklist_id) REFERENCES picklists(id) ON DELETE CASCADE
)
''',
  'CREATE INDEX picklist_items_picklist_id ON picklist_items(picklist_id)',
  '''
CREATE TABLE picklist_customers (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  phone TEXT,
  created_at TEXT NOT NULL
)
''',

  // Salesman. Nothing here points at items, stores, sales or the drawer. The
  // bought price sits apart because it is the owner's secret: it is never in
  // the device pull.
  '''
CREATE TABLE salesman_items (
  id TEXT PRIMARY KEY,
  base_name TEXT NOT NULL,
  batch_no INTEGER NOT NULL,
  name TEXT NOT NULL,
  unit TEXT NOT NULL,
  selling_price_minor_units INTEGER NOT NULL
    CHECK (selling_price_minor_units >= 0),
  quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
  came_at TEXT NOT NULL,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
)
''',
  '''
CREATE TABLE salesman_item_costs (
  id TEXT PRIMARY KEY,
  bought_price_minor_units INTEGER NOT NULL
    CHECK (bought_price_minor_units >= 0),
  updated_by TEXT NOT NULL,
  updated_at TEXT NOT NULL
)
''',
  '''
CREATE TABLE salesman_customers (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  phone TEXT,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
)
''',
  '''
CREATE TABLE salesman_sales (
  id TEXT PRIMARY KEY,
  sale_no INTEGER NOT NULL,
  item_id TEXT NOT NULL REFERENCES salesman_items(id),
  customer_id TEXT NOT NULL REFERENCES salesman_customers(id),
  quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
  unit_price_minor_units INTEGER NOT NULL
    CHECK (unit_price_minor_units >= 0),
  released_at TEXT,
  released_by TEXT,
  given_at TEXT,
  given_by TEXT,
  give_undone_at TEXT,
  give_undone_by TEXT,
  cancelled_at TEXT,
  cancelled_by TEXT,
  refund_cash_minor_units INTEGER CHECK (refund_cash_minor_units >= 0),
  refund_bank_minor_units INTEGER CHECK (refund_bank_minor_units >= 0),
  refund_bank_name TEXT,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
)
''',
  'CREATE INDEX salesman_sales_item_id ON salesman_sales(item_id)',
  '''
CREATE TABLE salesman_payments (
  id TEXT PRIMARY KEY,
  sale_id TEXT NOT NULL REFERENCES salesman_sales(id),
  method TEXT NOT NULL CHECK (method IN ('CASH', 'BANK')),
  amount_minor_units INTEGER NOT NULL CHECK (amount_minor_units > 0),
  bank_name TEXT,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  status TEXT CHECK (status IN ('PENDING', 'APPROVED', 'REJECTED')),
  decided_by TEXT,
  decided_at TEXT,
  shift_id TEXT,
  undone_at TEXT,
  undone_by TEXT
)
''',
  'CREATE INDEX salesman_payments_sale_id ON salesman_payments(sale_id)',
  '''
CREATE TABLE salesman_returns (
  id TEXT PRIMARY KEY,
  sale_id TEXT NOT NULL REFERENCES salesman_sales(id),
  quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
  cash_minor_units INTEGER NOT NULL DEFAULT 0 CHECK (cash_minor_units >= 0),
  bank_minor_units INTEGER NOT NULL DEFAULT 0 CHECK (bank_minor_units >= 0),
  bank_name TEXT,
  reason TEXT NOT NULL CHECK (trim(reason) <> ''),
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL
)
''',
  'CREATE INDEX salesman_returns_sale_id ON salesman_returns(sale_id)',
  '''
CREATE TABLE salesman_adjustments (
  id TEXT PRIMARY KEY,
  item_id TEXT NOT NULL REFERENCES salesman_items(id),
  delta_milliunits INTEGER NOT NULL CHECK (delta_milliunits <> 0),
  reason TEXT NOT NULL CHECK (trim(reason) <> ''),
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL
)
''',
  '''
CREATE INDEX salesman_adjustments_item_id
  ON salesman_adjustments(item_id)
''',

  // Changes waiting for the cloud, written in the same transaction as the change.
  '''
CREATE TABLE sync_outbox (
  id TEXT PRIMARY KEY,
  entity_type TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  operation TEXT NOT NULL,
  payload TEXT NOT NULL,
  created_at TEXT NOT NULL,
  synced_at TEXT,
  status TEXT NOT NULL DEFAULT 'pending',
  last_error TEXT,
  quarantined_at TEXT,
  next_attempt_at TEXT,
  attempt_count INTEGER NOT NULL DEFAULT 0
)
''',
  '''
CREATE INDEX sync_outbox_next_attempt
  ON sync_outbox(next_attempt_at, created_at)
''',
  'CREATE INDEX sync_outbox_pending ON sync_outbox(synced_at)',
  '''
CREATE INDEX sync_outbox_quarantined
  ON sync_outbox(status) WHERE status = 'quarantined'
''',
];
