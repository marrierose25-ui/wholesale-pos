# Database Schema (SQLite, schema version 52)

> Current snapshot (2026-12-06): the system has 3 Supabase Edge Functions and 27
> timestamped migrations under `backend/supabase/migrations/`. SQLite schema v43
> includes the inventory foundation, fail-closed direct-POS store eligibility,
> sale-line store snapshots, non-negative stock guards, the durable POS stock
> movement ledger, the cloud-authoritative stock baseline with pending/applied/
> rejected movement states, owner-reviewed offline conflict records, the
> immutable physical stock adjustment ledger, procurement (suppliers, purchase
> orders, goods receipts), direct purchases (immediate buy-and-stock), multi-image
> product support with composite primary key `(product_id, image_id)` and legacy
> `'primary'` backfill, product categories with archive support, product weight
> and description text fields, and a store `code` column with partial unique index.
> This document is maintained against the current native database source.

This document describes the local SQLite database used by the native app. The
Flutter application lives in `frontend/`; the database engine and all schema
definitions live in `backend/dart/pos_local_engine/lib/src/database/local_database.dart`.
The cloud/Supabase side is documented under `backend/supabase/`.

## Conventions

- **Money:** stored as `INTEGER` minor units (e.g., `1250` = 12.50 Br). Never floating point.
- **Billing quantities:** stored as `INTEGER` milliunits (e.g., `2000` = 2.000) where a numeric quantity is meaningful; `NULL` for free-text/manual-amount lines.
- **IDs:** UUID strings generated on the device.
- **Snapshots:** `sale_items` stores the product name and price at sale time; it never joins to the current product price.
- **Timestamps:** ISO-8601 strings (`DateTime.toIso8601String()`), compared as strings for ranges and sorted descending for history.
- **Foreign keys:** enabled with `PRAGMA foreign_keys = ON` on every connection.

## Tables

### `users`

- `id` TEXT PK
- `username` TEXT UNIQUE NOT NULL — the login identifier: the account's phone
  number in one canonical form (0 + 9/7 + 8 digits, e.g. `0912345678`), looked up
  case-insensitively. The seeded training account stores the literal `demo`.
- `password_hash` TEXT NOT NULL (`pbkdf2-sha256$v=1$i=<iterations>$<base64>`)
- `salt` TEXT NOT NULL (random per user)
- `role` TEXT NOT NULL (`OWNER` or `CASHIER`)
- `is_active` INTEGER NOT NULL DEFAULT 1
- `permissions` TEXT NOT NULL DEFAULT `'[]'` — feature keys a staff account may open (owners bypass it)
- `is_demo` INTEGER NOT NULL DEFAULT 0 — the permanent training account; it can never be deactivated or deleted
- `deleted_at` TEXT (nullable) — set when a *deactivated* account is deleted but still owns history
- `created_at` TEXT NOT NULL

Deleting an account is a two-step, owner-only action. An account that never recorded a sale, shift, cash movement or void request is removed outright, which frees its phone number. One that did keeps its row with `deleted_at` set (the foreign keys would otherwise be violated and old sales would lose their cashier); such rows are hidden from the Users list, from login and from session restore, and re-creating the same phone number reuses the row so the history stays attributed. The demo account and the acting owner's own row are always refused.

### `products`

- `id` TEXT PK, `name`, `code` (UNIQUE, nullable for pre-v34 rows, backfilled with `id`), `category`, `unit`
- `selling_price_minor_units` INTEGER
- `bought_price_minor_units` INTEGER — catalogue cost; never returned by POS lookup
- `avg_cost_mm` INTEGER NULL (v45) — moving weighted-average cost per *smallest* unit in milli-minor units (cost of one smallest unit × 1,000,000), maintained by every stock-affecting write and rescaled inversely on unit-chain changes. Server-authoritative over sync: client product payloads cannot set it. NULL = unknown
- `weight_text` TEXT (nullable) — free-form weight specification (e.g., "500g", "1kg")
- `description_text` TEXT (nullable) — free-form product description
- `image_id` TEXT (nullable) — stable image identity for the composite PK; nullable — products without a photo carry no image row
- `pack_units_json` TEXT (nullable, v37; semantics v38) — JSON array of smaller sub-units ordered biggest → smallest (`{unit, factor_milliunits, price_minor_units?}`), where each factor is how many of that unit fit inside the unit directly above (×1000) and the optional price is the sell price per that unit (absent = proportional share of the biggest-unit price). `unit` is the biggest unit and prices are quoted per it; every stored quantity is counted in the smallest unit (the last pack entry, or `unit` when no packs exist). Changing the sizes on a stocked product keeps the biggest-unit count: balances and reorder thresholds are rescaled through posted `ADJUSTMENT` stock operations (owner decision 2026-12-13; see `docs/CLOUD_SYNC.md`)
- `is_active` INTEGER, `created_at`, `updated_at`

Fresh installs carry `code` as NOT NULL (every create path sets it); the nullability difference on upgraded databases is invisible to the app because every pre-v34 row is backfilled with its `id` at migration time.

### `stores`

- `id` TEXT PK, `name` TEXT NOT NULL
- `pos_direct_deduction` INTEGER NOT NULL DEFAULT 0 (`0`/`1`) — explicit authorization for ordinary direct POS stock deduction
- `code` TEXT (nullable, backfilled with `id` for pre-v34 rows) — store code for external integrations; a partial unique index `stores_code_unique` enforces uniqueness only for non-NULL values
- `created_at`, `updated_at`, `deleted_at`

Eligibility defaults to false for historical and newly created stores. Names,
IDs, and balances are not store-type signals. Only an inventory-authorized actor
may classify a store; the future warehouse-connected store remains ineligible
until its separately scoped workflow exists.

### `store_inventory`

- `id` TEXT PK, `store_id`, `product_id`
- `on_hand_milliunits` INTEGER NOT NULL DEFAULT 0 — local provisional projection (cloud baseline + unacknowledged local movements + open conflict reservations)
- `cloud_on_hand_milliunits` INTEGER NOT NULL DEFAULT 0 — cloud-authoritative baseline; never includes unacknowledged local work
- `reorder_milliunits` INTEGER NOT NULL DEFAULT 0
- `movement_sync_seq` INTEGER NOT NULL DEFAULT 0 — highest applied cloud movement/adjustment sequence for this stock row
- `created_at`, `updated_at`, `deleted_at`

Insert and update triggers reject negative on-hand balances. A partial unique
index permits one live row per store/product pair. `on_hand_milliunits` remains
the local balance source of truth; POS deductions and void restorations change
it only in the same transaction that appends their ledger movement.

### `stock_operations`

v31 non-sale stock work headers: `id` TEXT PK, `kind` (`ADJUSTMENT`/`TRANSFER`/`STOCKTAKE`/`PURCHASE_RECEIPT`), `status` (`DRAFT`/`POSTED`/`CANCELLED` — `POSTED`/`CANCELLED` terminal), `store_id`, `to_store_id` (required iff `TRANSFER`), `notes`, `created_by`, `created_at`, `posted_at`, `source_kind`/`source_id` TEXT NULL (v45 — generic origin pointer reserved for later phases). One transaction writes the header, its count lines, movement legs, balance updates, audit and outbox entry; posted operations are immutable.

### `stocktake_lines`

v31 immutable count snapshots, PK `(operation_id, product_id)`: `counted_milliunits`, `system_milliunits` (the expected quantity captured at count time — confirmation rejects stale counts instead of overwriting intervening movements).

### `stock_movements` (v31)

- `id` TEXT PK — deterministic `stock:<sale-item-id>:deduct|restore` for sales, `{operation_id}:mv:{seq}` for operations
- `sale_id`, `sale_item_id` (nullable for operation movements), `operation_id` FK -> stock_operations
- `kind` — `SALE_DEDUCTION`/`VOID_RESTORATION` plus `ADJUSTMENT_IN/OUT`, `TRANSFER_OUT/IN`, `STOCKTAKE_IN/OUT`, `PURCHASE_RECEIPT`, `SALE_RETURN`
- `store_id`, `product_id` — original deduction target, retained for exact reversal
- `quantity_milliunits` INTEGER CHECK (> 0)
- `occurred_at`, `created_at`, `created_by`
- `cloud_seq` INTEGER (nullable, unique when present)
- `status` TEXT NOT NULL DEFAULT `'PENDING'` (`PENDING`/`APPLIED`/`REJECTED`) — local lifecycle until the cloud acknowledges the movement
- `unit_cost_mm` INTEGER NULL (v45) — the per-smallest-unit cost the movement carried: inbound purchases recompute `products.avg_cost_mm` with it; every other movement stamps the average at posting time so the ledger stays cost-auditable

Append-only POS inventory events. A unique `(sale_item_id, kind)` index makes a
replayed deduction or restoration a no-op at the persistence boundary. Triggers
require a deduction to match its original sale line and a restoration to match
an existing deduction's sale, store, product, and quantity. Manual and historical
lines without `stock_store_id` create no movements. Voids reverse the ledger's
original store rather than a later-edited sale selection. Backups carry both
balances and movement identities, so restoring never replays a sale into stock.

The PostgreSQL counterparts are `stock_movements` (same kinds plus `operation_id`),
`stock_operations`, `stocktake_lines`, `inventory_sync_conflicts`,
`inventory_stock_adjustments`, and `store_inventory.movement_sync_seq`,
introduced by forward-only migrations `20261213000000`–`20261219000000`.
Cloud movements have the same deterministic identities, plus applied/rejected
status and a globally ordered `cloud_seq`. `store_inventory.on_hand_milliunits`
remains the only balance source of truth; the ledger records why and how it
changed. `pos_apply_stock_operation` applies one staged operation aggregate
atomically — header, count lines, movements and balance updates — under the
shared movement-sequence advisory lock; `POSTED`/`CANCELLED` are terminal and a
`TRANSFER_IN` leg creates the destination stock row (inheriting the source
reorder threshold) when none exists.

### `inventory_sync_conflicts`

Device-local copy of cloud-reported stock discrepancies awaiting owner
reconciliation: `id`, `movement_id`, `sale_id`, `sale_item_id`, `kind`,
`store_id`, `product_id`, `requested_milliunits`, `available_milliunits`,
`reason_code`, `details`, `status` (`OPEN`/`RESOLVED`), `resolution_note`,
`resolved_by`, `resolved_at`, `counted_on_hand_milliunits`, `created_at`,
`received_at`. An OPEN rejected sale remains visible as an inventory
reservation until the owner records a physical count.

### `inventory_stock_adjustments`

Immutable audit feed of owner physical stock counts used to reconcile offline
conflicts: `id`, `conflict_id` (unique), `movement_id`, `sale_id`,
`sale_item_id`, `store_id`, `product_id`, `previous_on_hand_milliunits`,
`counted_on_hand_milliunits`, `adjustment_seq` (unique, positive — drawn from
the shared movement sequence so later snapshots cannot overwrite it),
`resolution_note`, `created_by`, `created_at`, `received_at`.

### `devices`

- `id` TEXT PK — stable per installation, persisted in `device_id.txt` next to the database
- `name`, `platform`, `license_key`, `last_sync_at`

### `shifts`

- `id` TEXT PK, `cashier_id` TEXT
- `opening_cash_minor_units`, `closing_cash_minor_units`, `expected_cash_minor_units`
- `status` TEXT (`OPEN`/`CLOSED`), `opened_at`, `closed_at`

A partial unique index (`one_open_shift`) plus insert/update triggers enforce at most one open shift.

### `cash_movements`

- `id` TEXT PK, `shift_id` TEXT FK -> shifts, `user_id` TEXT FK -> users
- `type` TEXT (`DEPOSIT`, `WITHDRAWAL`, `EXPENSE`), `amount_minor_units`, `reason`, `created_at`
- `purpose` TEXT (v51, nullable; `WORKERS_PAY` marks a workers' pay payout)
- void columns (v50): `void_status`, `void_reason`, `void_requested_by`, `void_requested_at`, `voided_by`, `voided_at`

### `sales`

- `id` TEXT PK, `receipt_number` TEXT UNIQUE (`REC-YYYYMMDD-NNNN`, sequential per day)
- `cashier_id` FK -> users, `device_id` FK -> devices, `shift_id` FK -> shifts
- `customer_name` TEXT free text, `customer_id` TEXT (v36) — links the sale's loan portion to a `pos_customers` receivables record; null for walk-in sales
- `payment_method` (`CASH`/`BANK`/`LOAN`/`MIXED`). The header names the shape of the sale; the actual tenders live in `sale_payments` (v35). `LOAN`/`MIXED` leave money outstanding as customer credit and are excluded from the dashboard revenue, the reports aggregates and the register drawer math; only `CASH`/`BANK` tenders feed those figures.
- `subtotal_minor_units`, `discount_minor_units`, `total_minor_units`
- `amount_paid_minor_units`, `change_minor_units`
- `status` (`COMPLETED`/`VOIDED`), `void_reason`, `voided_at`, `voided_by`, `voided_shift_id`
- `collect_later` INTEGER (v46) — `1` marks a collect-later sale: stock left in full at sale time and the uncollected remainder waits in the append-only `sale_pickups` ledger until the customer collects (PICKUP) or the owner cancels/swaps it (CANCEL)
- `created_at` TEXT NOT NULL (local wall clock when recorded, converted to UTC for cloud sync)
- `synced_at` TEXT (when the sale was last pulled from cloud)

**Important Note**: Offline sales are recorded with the real transaction time from `DateTime.now()` in the native application layer. Every outbox payload is converted to UTC on enqueue (`SyncOutbox.payloadTimestampsToUtc`, which applies `timestampsToUtc()` to each row; a bare calendar date is left as is). On the cloud, `pos_sync_apply` books the sale and then restamps it, its `sale_payments` rows, and synced cash movements with the till's `created_at`, clamped to [cloud time − 7 days, cloud time + 10 minutes] (`20270108000000_sync_business_time.sql`, BIZ-01). A sale made offline on day D therefore reports on day D everywhere. A replayed push keeps the first booking time; a missing or unreadable device time keeps the cloud time; browser (`pos-api`) sales are booked live with the cloud time. Stock movements and audit rows keep the time the cloud recorded them.

Voids are soft deletes. `voided_shift_id` attributes the cash refund to the shift that was open when the void happened; refunds fall back to the original `shift_id` for legacy voids.

### `void_requests` (cashier-initiated, owner-approved voids)

- `id` TEXT PK
- `sale_id` TEXT FK -> sales
- `requested_by` TEXT FK -> users (the cashier who flagged the sale)
- `reason` TEXT NOT NULL
- `status` TEXT NOT NULL (`PENDING`/`APPROVED`/`REJECTED`, default `PENDING`)
- `created_at` TEXT NOT NULL
- `decided_by` TEXT FK -> users (nullable — set when the owner approves/rejects)
- `decided_at` TEXT (nullable)

A pending request leaves the sale `COMPLETED` and does not touch revenue or the cash drawer. Only an active `OWNER` may approve (which runs the normal void path, marking the sale `VOIDED` and stamping `voided_shift_id`) or reject. A direct owner void auto-settles any `PENDING` request on that sale.

### `sale_items`

- `id` TEXT PK, `sale_id` FK -> sales ON DELETE CASCADE
- `product_id` TEXT (catalog ID, or `MANUAL` for free-form items)
- `stock_store_id` TEXT nullable — original store selected for an inventory-linked line; null for manual and historical rows

> **Write rule (POS checkout modernization):** `SqfliteSaleRepository.saveSale` now rejects *new* sale lines whose `product_id` is empty/`MANUAL`, whose `stock_store_id` is null, whose billing quantity is missing or non-positive, whose prices/discounts/totals are negative, or whose `line_total` does not equal `price × qty − discount` in integer minor units. Stock sufficiency is enforced separately by the conditional `store_inventory` UPDATE inside the same transaction (insufficient stock aborts the whole sale). Historical `MANUAL`/null-store rows are never re-validated on read, restore, or sync — they remain valid reporting data.

- `product_name_snapshot`, `unit_price_snapshot_minor_units`
- `quantity_text` TEXT NOT NULL — the operator's exact wording (e.g. `"2 boxes and 1 piece"), never parsed for billing
- `billing_quantity_milliunits` INTEGER NULL — the numeric quantity actually charged, in milliunits of the *billed* unit (v37/v38: the biggest unit or a smaller pack unit); `NULL` when the line is billed by a manual amount instead of a quantity
- `unit_factor_milliunits` INTEGER NULL (v37) — smallest-unit milliunits inside 1000 billed milliunits (a carton of 12 pieces billed as cartons = `12000`); `NULL`/`1000` means the line was billed in the smallest unit. Stock deduction multiplies billing qty × factor to get stock milliunits
- `line_discount_minor_units`, `line_total_minor_units`
- `unit_cost_mm` INTEGER NULL (v45) — snapshot of the product's `avg_cost_mm` at sale time; NULL on pre-v45 rows means cost unknown. Void/return stock comes back at this cost so the moving average only blends true new inbound purchases
- `notes` TEXT — free-text remark on the line

### `picklists` (warehouse fulfillment)

- `id` TEXT PK, `customer_name` TEXT NOT NULL, `status` TEXT, `created_by` TEXT
- `created_at`, `updated_at`, `deleted_at` (soft-delete tombstone)

### `picklist_items`

- `id` TEXT PK, `picklist_id` TEXT FK -> `picklists` ON DELETE CASCADE
- `product_name`, `requested_qty`, `taken_qty`, `unit`, `unit_price_minor_units`, `line_total_minor_units`
- `sale_item_id` TEXT NULL (v46) — set only on auto-generated picklist lines: the `sale_items` row this line fulfils. Ticking such a line records a PICKUP for the sale line's waiting quantity in the same transaction; manual lists leave it NULL
- `pickup_milliunits` INTEGER NULL (v47) — exact smallest-unit collect-later quantity this line represents; ticking records this exact quantity instead of rounding `requested_qty`
- `pickup_store_id` TEXT NULL (v47) — warehouse store chosen for the send-to-warehouse line; when it differs from the sale line's `stock_store_id`, ticking posts a TRANSFER from the warehouse to the counter
- `updated_at`, `deleted_at` (soft-delete tombstone)

### `picklist_customers`

- `id` TEXT PK, `name` TEXT NOT NULL, `phone`, `created_at` — reusable warehouse customer directory, separate from POS users and credit customers.

### `suppliers` (v32)

- `id` TEXT PK, `name` TEXT NOT NULL, `phone`, `email`, `address`, `is_active` INTEGER NOT NULL DEFAULT 1, `archived` INTEGER NOT NULL DEFAULT 0, `created_at`, `updated_at`

### `purchase_orders` (v32)

- `id` TEXT PK, `supplier_id` FK -> suppliers, `store_id` FK -> stores, `status` TEXT (`DRAFT`/`ORDERED`/`PARTIAL`/`RECEIVED`/`CANCELLED`), `notes`, `created_by`, `created_at`, `updated_at`

### `purchase_order_lines` (v32)

- `id` TEXT PK, `order_id` FK -> purchase_orders ON DELETE CASCADE, `product_id` FK -> products, `product_name` TEXT NOT NULL, `unit` TEXT NOT NULL, `ordered_milliunits` INTEGER NOT NULL, `received_milliunits` INTEGER NOT NULL DEFAULT 0, `unit_cost_minor_units` INTEGER NOT NULL, `line_no` INTEGER NOT NULL, `created_at`, `updated_at`

### `purchase_receipts` (v32)

- `id` TEXT PK, `order_id` FK -> purchase_orders, `store_id` FK -> stores, `status` TEXT (`DRAFT`/`POSTED`/`CANCELLED`), `notes`, `created_by`, `created_at`, `updated_at`

### `purchase_receipt_lines` (v32)

- `id` TEXT PK, `receipt_id` FK -> purchase_receipts ON DELETE CASCADE, `order_line_id` FK -> purchase_order_lines, `received_milliunits` INTEGER NOT NULL, `unit_cost_minor_units` INTEGER NOT NULL, `created_at`, `updated_at`

### `direct_purchases` (v33)

- `id` TEXT PK, `store_id` FK -> stores, `payment_method` TEXT (`CASH`/`BANK`/`LOAN`), `notes`, `status` TEXT (`POSTED`), `purchaser_id` FK -> users, `purchased_at` TEXT NOT NULL, `created_at`, `updated_at`

### `direct_purchase_lines` (v33)

- `id` TEXT PK, `purchase_id` FK -> direct_purchases ON DELETE CASCADE, `product_id` FK -> products, `product_name` TEXT NOT NULL, `unit` TEXT NOT NULL, `quantity_milliunits` INTEGER NOT NULL, `unit_cost_minor_units` INTEGER NOT NULL, `line_no` INTEGER NOT NULL, `created_at`, `updated_at`

### `sale_payments` (v35)

The tender split behind every sale. One row per payment method actually used; a legacy sale with no rows falls back to its header `payment_method` for reporting.

- `id` TEXT PK, `sale_id` FK -> sales ON DELETE CASCADE
- `method` TEXT (`CASH`/`BANK`/`LOAN`)
- `amount_minor_units` INTEGER NOT NULL (> 0)
- `created_at` TEXT NOT NULL

Invariants enforced by `SqfliteSaleRepository._validatePayments`: amounts are positive, methods are distinct, the rows sum exactly to `sales.total_minor_units`, and the derived method (`deriveSalePaymentMethod`: none collected → `LOAN`, one tender → `CASH`/`BANK`, otherwise `MIXED`) matches the header. For `MIXED`, `amount_paid` must equal the cash+bank tenders with zero change; the single-tender methods keep the legacy flat-field rules.

### `sale_pickups` (v46)

The append-only collect-later ledger behind `sales.collect_later`. A collect-later sale deducts its full quantity from stock at sale time; this table then records what the customer actually collected (`PICKUP`) and what the owner cancelled (`CANCEL`, which returns stock via a `PICKUP_CANCEL` stock operation and refunds through `refund_minor_units`/`refund_method`). Rows are never updated or deleted — `sale_pickups_no_update`/`sale_pickups_no_delete` triggers abort both — and every write enqueues a `sale_pickup` outbox entry in the same transaction.

- `id` TEXT PK, `sale_id` FK -> sales ON DELETE CASCADE, `sale_item_id` FK -> sale_items ON DELETE CASCADE
- `kind` TEXT (`PICKUP`/`CANCEL`), `quantity_milliunits` INTEGER NOT NULL (> 0, in the line's *smallest* unit)
- `refund_minor_units` INTEGER NOT NULL DEFAULT 0 — the amount actually refunded or credited; always equals the cancelled quantity's revenue share (D-REFUND), `0` on PICKUP rows
- `refund_method` TEXT (`CASH`/`BANK`/`LOAN`) — `LOAN` credits the customer's debt instead of paying out (D-LOAN)
- `shift_id` FK -> shifts (drawer attribution for CASH refunds), `created_by` FK -> users, `created_at`, `note` (`SWAP:<new receipt>` on swap cancellations)

Waiting quantity per line = ordered (billing qty × `unit_factor_milliunits`) − Σ PICKUP − Σ CANCEL, computed by `CollectLaterMath`. The take-now portion of a collect-later sale is written as initial `PICKUP` rows inside `saveSale`'s transaction; auto-picklist ticks and the Pickups screens append the rest.

### `bulk_orders` (v48)

The header of a bulk order — a big sale arranged for a customer and paid later (F2). An order moves `OPEN` → owner `check` → owner `release`; only a released order can be taken from or paid. `status` stays `OPEN`/`CANCELLED`; cancellation is per-line (`bulk_order_lines.cancelled_milliunits`) plus an optional whole-order cancel that cancels every remaining line. `order_no` is the server-assigned per-tenant display number (null until synced, like `pos_customers.customer_no`).

- `id` TEXT PK, `order_no` INTEGER NULL, `customer_id` FK -> pos_customers, `store_id` FK -> stores
- `status` TEXT (`OPEN`/`CANCELLED`), `note` TEXT
- `created_by`, `created_at`, `updated_at`
- `checked_at`/`checked_by`, `released_at`/`released_by`, `cancelled_at`/`cancelled_by` — lifecycle stamps written by the owner-only transitions

### `bulk_order_lines` (v48)

One ordered line per product on a bulk order. Prices are snapshotted at entry: `list_price_minor_units` is the catalogue price, `unit_price_minor_units` the agreed price, `workers_price_minor_units` an optional per-unit amount owed to workers (paid out of the same payment ledger, tracked separately from the items part). `unit_factor_milliunits` converts the billed unit to the product's smallest stock unit; `quantity_milliunits` is in that smallest unit.

- `id` TEXT PK, `order_id` FK -> bulk_orders ON DELETE CASCADE, `line_no` INTEGER
- `product_id` FK -> products, `product_name_snapshot`, `unit_label`, `unit_factor_milliunits`
- `quantity_milliunits` (> 0), `list_price_minor_units`/`unit_price_minor_units`/`workers_price_minor_units` (≥ 0)
- `unit_cost_mm` INTEGER NULL — average-cost stamp taken when the line is added to a checked order, so later takes value stock correctly
- `cancelled_milliunits` (≥ 0) — quantity cancelled by the owner; remaining = quantity − cancelled − taken
- `created_at`, `updated_at`, `deleted_at` (soft delete for removed draft lines)

### `bulk_order_takes` (v48)

Append-only take/return ledger — the warehouse worker's tick. A `TAKE` row records quantity leaving stock for the order (posts a `BULK_ORDER_TAKE` stock operation in the same transaction); a `RETURN` row records untaken stock coming back (`BULK_ORDER_RETURN`, cost-bearing). Rows are never updated or deleted — `bulk_order_takes_no_update`/`bulk_order_takes_no_delete` triggers abort both — and every write enqueues a `bulk_order_take` outbox entry.

- `id` TEXT PK, `order_id` FK -> bulk_orders, `line_id` FK -> bulk_order_lines
- `kind` TEXT (`TAKE`/`RETURN`), `quantity_milliunits` (> 0, smallest unit)
- `stock_operation_id` — the stock operation the take/return posted
- `created_by`, `created_at`

### `bulk_order_payments` (v48)

Append-only payment/refund ledger for a bulk order. Each row splits the amount into the items part (what the customer owes for goods) and the workers part (what is owed to workers); `BulkOrderMath` derives items/workers paid and balances from these rows — nothing stores a running total.

- `id` TEXT PK, `order_id` FK -> bulk_orders
- `kind` TEXT (`PAYMENT`/`REFUND`), `method` TEXT (`CASH`/`BANK`)
- `amount_minor_units` (> 0) = `items_part_minor_units` + `workers_part_minor_units` (CHECK)
- `shift_id` FK -> shifts (drawer attribution for CASH), `created_by`, `created_at`

`SqfliteBulkOrderRepository` guards the lifecycle: only the creator (or owner) edits an open order, only the owner checks/releases/unchecks/cancels, takes require a released open order and remaining untaken quantity, and payments require remaining balance. Cashiers with the `bulk_orders_take` tick may tick released rows but cannot edit, check, release, pay or cancel.

### `shop_profile` (v49)

One optional row per shop holding the printed-document header. Every field is optional and nullable; only the owner may save it.

- `id` TEXT PK CHECK (`id = 'shop'`)
- `name`, `phone`, `address`, `tin`, `footer_note`, `logo_base64` TEXT NULL (logo is a resized PNG data URL, ≤ 200 KB)
- `updated_at` TEXT NOT NULL, `updated_by` TEXT
- Synced through the `shop_profile` outbox key (mutable entity, one row); `SqfliteShopProfileRepository` refuses saves from non-owners and enqueues the outbox entry in the same transaction.

### `pos_customers` (v36)

The till-side receivables directory — distinct from the tenant `customers` table and from `picklist_customers`.

- `id` TEXT PK, `name` TEXT NOT NULL, `phone` TEXT, `notes` TEXT
- `customer_no` INTEGER NULL (v47) — server-assigned per-tenant number (the cloud trigger fills `MAX + 1`); null for customers created offline until they sync, shown as "New"
- `created_at`, `updated_at`, `deleted_at` (soft delete — history survives)

### `credit_repayments` (v36)

Append-only debt-collection ledger. A customer's balance is always derived: `SUM(LOAN sale_payments on COMPLETED sales) − SUM(cash+bank here)`; nothing stores a running total. A row with id `refund:<sale id>` (schema v44) is a refund paid out when a part-repaid credit sale was voided: its amounts are negative, and it is written by the void itself, never queued for sync.

- `id` TEXT PK, `customer_id` FK -> pos_customers
- `cash_minor_units`, `bank_minor_units` INTEGER NOT NULL (both ≥ 0 with a positive sum; both ≤ 0 with a negative sum only for a `refund:` id)
- `note` TEXT, `shift_id` FK -> shifts (cash attribution), `created_by` FK -> users
- `created_at` TEXT NOT NULL

`SqfliteCreditRepository.recordRepayment` validates in one transaction: customer exists and is not deleted, split is positive, amount does not exceed the outstanding balance, shift exists. It writes the row plus an outbox entry and an audit row atomically.

### `product_categories` (v34)

- `id` TEXT PK
- `name` TEXT NOT NULL — category label (e.g., "Beverages", "Snacks")
- `archived` INTEGER NOT NULL DEFAULT 0 — soft archive; archived categories are hidden from the active picker but remain on existing products
- `created_at` TEXT NOT NULL
- `updated_at` TEXT NOT NULL

Categories are user-defined. The "Other" category is a convention (not a seeded row) and can be created/deleted like any other.

### `product_images` (v25, rebuilt v34)

v25 created this as a single-column PK on `product_id`. Schema v34 rebuilds it to a composite PK `(product_id, image_id)` so a product can have multiple images (up to 5):

- `product_id` TEXT NOT NULL
- `image_id` TEXT NOT NULL — stable per-image identity; legacy rows are backfilled with `image_id = 'primary'`
- `sort_order` INTEGER NOT NULL DEFAULT 0 — display order (0 = hero image)
- `jpeg_bytes` BLOB NOT NULL — compressed JPEG bytes
- `created_at` TEXT NOT NULL
- `updated_at` TEXT (nullable)

PRIMARY KEY `(product_id, image_id)`, FOREIGN KEY `product_id` REFERENCES `products(id)` ON DELETE CASCADE.

The hero image (`sort_order = 0`) mirrors its `image_id` onto `products.image_id` so the catalogue row can reference its primary photo without a join. The cloud `saveProductImage` action uses the same composite PK `(customer_id, product_id, image_id)` with `onConflict: "customer_id,product_id,image_id"`.

### `audit_logs`

- `id` TEXT PK, `user_id` TEXT (nullable for unknown login attempts)
- `action` TEXT (e.g. `LOGIN_SUCCEEDED`, `LOGIN_FAILED`, `SALE_COMPLETED`, `SALE_VOIDED`, `SHIFT_OPENED`, `SHIFT_CLOSED`, `CASH_MOVEMENT_ADDED`, `PASSWORD_CHANGED`, `PASSWORD_RESET`, `USER_CREATED`, `USER_ACTIVATED`, `USER_DEACTIVATED`, `USER_DELETED`, `USER_PHONE_CHANGED`, `BACKUP_EXPORTED`, `BACKUP_RESTORED`, and `FINANCE_*` for money-tracking mutations)
- `details` TEXT, `created_at` TEXT

### `counters`

- `name` TEXT PK (e.g. `receipt-20261021`), `value` INTEGER — sequential receipt allocation.

### `settings`

- `key` TEXT PK, `value` TEXT — currently stores `theme_mode` (`light`/`dark`), `remember_login` (`1`/`0`, opt-in persistent sign-in, default off), `auth_session` (opaque JSON nonce for a persisted sign-in; never the password or hash) and `profit_tracking_started_at` (v45 — ISO UTC timestamp written once at upgrade/create; marks when average-cost tracking began so later profit reports do not price pre-tracking stock).

### `sync_outbox` (transactional cloud-sync change queue)

- `id` TEXT PK, `entity_type` TEXT (`sale`, `shift`, `cash_movement`, `void_request`, `user`, `product`, `picklist`, `picklist_item`, `store`, `store_inventory`, `product_image`, `stock_operation`, `supplier`, `purchase_order`, `purchase_receipt`, `product_category`, `bulk_order`, `bulk_order_take`, `bulk_order_payment`, `sale_edit`, `purchase_edit`, `workers_pay_entry`, `bulk_customer`, `bulk_customer_price`), `entity_id` TEXT
- `operation` TEXT (`UPSERT`/`DELETE`), `payload` TEXT (serialized aggregate: the row plus any children)
- `created_at` TEXT, `synced_at` TEXT (null until acknowledged), `status` TEXT (`pending`/`quarantined`), `last_error` TEXT, `quarantined_at` TEXT
- `next_attempt_at` TEXT (UTC, second precision; null = send now) and `attempt_count` INTEGER NOT NULL DEFAULT 0 (schema v43, SYNC-06): a row the server deferred is skipped until `next_attempt_at`, which moves out by min(2^attempt_count, 60) minutes per deferral. `last_error` then holds the deferral reason shown as "N waiting: reason" on the Settings sync tile. Pending rows are read oldest first with `id` as the tie-break.
- Appended **inside the same transaction** as the corresponding business write. The configured cloud sync backend drains pending rows; a confirmed apply is acknowledged, retryable/deferred rows remain queued, and permanent refusals are retained in quarantine for operator recovery. SQLite remains the operational source of truth for native tills. See `docs/CLOUD_SYNC.md`. The outbox itself is intentionally not included in JSON backups; a restore clears the local queue and sync cursors so the restored till reconciles from the beginning.

## Indexes

- `one_open_shift` (partial unique on `shifts.status WHERE status = 'OPEN'`)
- `sales_shift_id`, `sales_created_at`
- `sale_items_sale_id`
- `audit_logs_created_at`
- `cash_movements_shift_id`
- `void_requests_sale_id`, `void_requests_status`
- `sync_outbox_pending` (on `sync_outbox.synced_at`)
- `sync_outbox_quarantined` (partial index on `sync_outbox.status = 'quarantined'`, schema v24)
- `sync_outbox_next_attempt` (on `sync_outbox(next_attempt_at, created_at)`, schema v43)
- `picklist_items_picklist_id` (on `picklist_items.picklist_id`)
- `stores_pos_direct_deduction` (partial, live eligible stores)
- `sale_items_stock_store_id`
- `store_inventory_pair` (partial unique, live store/product rows)
- `stock_movements_sale_line_kind` (unique movement identity per sale line and kind)
- `stock_movements_sale_id`
- `stock_movements_store_product` (store/product/cloud sequence)
- `stock_movements_cloud_seq` (partial unique)
- `inventory_sync_conflicts_store_product` (store/product/status)
- `inventory_sync_conflicts_sale` (sale/status)
- `inventory_stock_adjustments_store_product_seq` (store/product/adjustment sequence)
- `stores_code_unique` (partial unique on `stores.code WHERE code IS NOT NULL`, v34)
- `sale_pickups_sale_id` (on `sale_pickups(sale_id, created_at)`, v46)
- `sale_pickups_sale_item_id` (on `sale_pickups(sale_item_id, kind)`, v46)
- `bulk_orders_customer_id` (on `bulk_orders(customer_id)`, v48)
- `bulk_orders_status_checked` (on `bulk_orders(status, checked_at)`, v48)
- `bulk_order_lines_order_id` (on `bulk_order_lines(order_id)`, v48)
- `bulk_order_takes_line_id` (on `bulk_order_takes(line_id)`, v48)
- `bulk_order_payments_order_id` (on `bulk_order_payments(order_id)`, v48)
- `bulk_order_payments_shift_id` (on `bulk_order_payments(shift_id)`, v48)

## Migrations

`LocalDatabase.schemaVersion` (`backend/dart/pos_local_engine/lib/src/database/local_database.dart`) is the single source of truth (currently `54`). Both `onCreate` and `onUpgrade` build the same final shape:

- v2: shifts
- v3: `sales.payment_method`
- v4: `users.salt`, `sales.shift_id`, `sales.void_reason`, `cash_movements`
- v5: void attribution columns, `cash_movements.user_id`, open-shift index/triggers, shift index
- v6: rebuilds `cash_movements` with a real `user_id` foreign key, adds `counters`/`settings`, and creates all indexes/triggers on upgraded databases
- v7: rebuilds `sale_items` to replace the integer `quantity` with `quantity_text` (the old number is preserved as text), `billing_quantity_milliunits` (old quantity x 1000), and `notes`; adds `finance_categories`/`finance_entries` and the `finance_entries_category_id` index
- v8: adds the `void_requests` table with `void_requests_sale_id` and `void_requests_status` indexes
- v9: adds the `sync_outbox` table and `sync_outbox_pending` index (purely additive — no existing table or column is touched)
- v10: `finance_categories.deleted_at` (recycle bin) and `finance_entries.payment_method`
- v11: `users.permissions`, backfilled with today's cashier matrix so an upgrade never strips access
- v12: optional proof photo on `cash_movements`
- v13: `users.is_demo` (the permanent training account)
- v14: `users.deleted_at` (deleted accounts that still own history keep their row, hidden)
- v15: separate cloud-issued password hash columns so a browser-issued password never overwrites a device-set one
- v16: proof photos move from `cash_movements` into a BLOB table (`cash_movement_photos`); the old column is kept nullable for older builds
- v17: adds nullable `cash_movements.source_finance_entry_id` so a cloud and a local collection of the same finance entry deposit once, not twice. Historical movements are not automatically backfilled; see the financial-reconciliation note in the commercial-readiness report.
- v18: shift drawer ownership guard — a drawer belongs to an account (`_createShiftCashierGuards`)
- v19: `users.updated_at` conflict stamp so cloud sync cannot overwrite a newer edit with an older one
- v20: `picklists` + `picklist_items` tables (warehouse picklists) with `picklist_items_picklist_id` index
- v21: picklist line pricing (unit, unit price, line total) and reusable `picklist_customers` directory
- v22: soft-delete tombstones (`deleted_at`) on `picklists` and `picklist_items` so deletes propagate through sync
- v23: creates `picklist_items_picklist_id` with `CREATE INDEX IF NOT EXISTS`, converging the index onto databases created at v20 or later (fresh installs and v20/v21/v22 upgrades never ran the `<20` branch that introduces it)
- v24: adds `sync_outbox.status` (default `pending`), `last_error`, and `quarantined_at` so permanently refused synchronization rows can be retained for explicit recovery; creates the partial quarantine index.
- v25: inventory foundation — `stores`, `store_inventory`, `products.bought_price_minor_units`, and `product_images`
- v26: `product_images.updated_at` for newest-wins photo synchronization
- v27: `stores.pos_direct_deduction` (default false), `sale_items.stock_store_id` (nullable), eligibility/store indexes, and non-negative `store_inventory` triggers
- v28: additive `stock_movements` ledger, deterministic per-line identities, original-line/reversal guards, `store_inventory.movement_sync_seq`, and movement indexes
- v29: cloud-authoritative baseline — `store_inventory.cloud_on_hand_milliunits`, `stock_movements.status` (`PENDING`/`APPLIED`/`REJECTED`), the `inventory_sync_conflicts` table, and a one-time backfill projecting the cloud baseline from the current balance minus unacknowledged local movements
- v30: physical stock reconciliation — `inventory_sync_conflicts.counted_on_hand_milliunits` and the immutable `inventory_stock_adjustments` ledger
- v31: stock operations — generalized `stock_movements` (nullable sale refs, `operation_id`, eight directional kinds) plus `stock_operations` and `stocktake_lines`
- v32: procurement — `suppliers`, `purchase_orders`/`purchase_order_lines`, `purchase_receipts`/`purchase_receipt_lines`; `stock_operations.kind` gains `PURCHASE_RECEIPT` (header table rebuilt, rows preserved)
- v33: direct purchases — `direct_purchases` + `direct_purchase_lines`, an immediate buy-and-stock transaction with no supplier and no purchase order; its stock effect rides a `PURCHASE_RECEIPT` stock operation written in the same transaction
- v34: multi-image support — `product_images` rebuilt to composite PK `(product_id, image_id)` with legacy rows backfilled `image_id = 'primary'`, `sort_order = 0`; new `product_categories` table (id PK, name, archived, created_at, updated_at); `products.weight_text`, `description_text`, `code` (nullable-UNIQUE backfilled with row id), `image_id` (nullable); `stores.code` (nullable, backfilled with row id) plus partial unique index `stores_code_unique`
- v35: mixed payments — `sale_payments` child table (id, sale_id, method, amount_minor_units, created_at) so one sale can split Cash/Bank/Loan; reporting and drawer math read tenders with a header fallback for pre-v35 rows
- v36: customer credit — `sales.customer_id` (loan link), `pos_customers` receivables directory, `credit_repayments` append-only collection ledger with customer/shift/user foreign keys and indexes
- v37: multi-unit selling — `products.pack_units_json` (extra sellable units with their base-unit factors) and `sale_items.unit_factor_milliunits` (per-line snapshot of how many base units one billed unit contains, so deduction stays correct if the product's packs change later)
- v38: pack-unit semantics flip (pre-release correction) — `unit` becomes the biggest unit, `pack_units_json` entries become smaller sub-units chained downward (each factor = count per unit above ×1000), and all stored quantities are counted in the smallest unit; existing `pack_units_json` values are cleared because the v37 format is indistinguishable and never shipped
- v39: direct-purchase lines may be billed in any configured unit — `direct_purchase_lines.unit_factor_milliunits` snapshots the billed-unit → smallest-unit conversion per line (NULL marks pre-multi-unit rows, always billed in the biggest unit)
- v40: POS sale → warehouse picklist link — `stores.auto_picklist` (per-store opt-in: POS sales auto-generate a picklist) and `picklists.sale_id` (which sale an auto picklist fulfils; NULL for manual lists). Sale fulfilment is derived at read time from the completed picklist — no `sales` column needed, and the flag is consistent on every device because picklists sync. Web sales get the same list from `pos-api` (`auto:<sale id>`, added 2026-12-13).
- v41: convergence fix — databases that reached v40 before `picklists.sale_id` was added to the same step re-run both v40 column guards idempotently so the picklists column is guaranteed present. Fresh installs create the matching `picklists_sale_id` index so fresh and upgraded schemas carry the same index set
- v42: stock-ledger damage repair (DB-01) — the v31 `stock_movements` rebuild renamed the table and dropped it, which (a) rewrote `inventory_stock_adjustments.movement_id` onto the temporary `stock_movements_v28` name and (b) took the four movement indexes and both movement triggers with the dropped table. Two things changed:
  - **The v31 step no longer causes the damage.** `PRAGMA legacy_alter_table` does **not** stop SQLite rewriting `REFERENCES` clauses on `ALTER TABLE ... RENAME` (verified on SQLite 3.53.1) and does not keep indexes/triggers alive across the drop, so the rebuild now (1) rebuilds `inventory_stock_adjustments` from the fresh-install DDL when its foreign key names `stock_movements_v28` — before the old table is dropped, otherwise the drop aborts on the dependent rows — and (2) recreates any missing movement index/trigger after the drop, because `_createStockMovementSchema`'s `CREATE INDEX IF NOT EXISTS` statements are skipped while the originals still hang off the renamed table.
  - **Already-damaged installs are repaired** by the `<42` step, which detects both conditions before acting (`sqlite_master` for the indexes/triggers, `sqlite_master.sql` of `inventory_stock_adjustments` for the foreign key) and does nothing on a healthy database. The step is idempotent.
  - Fixtures: `test/fixtures/database/v30/` (real v30 from `f74cd12`, one sale movement and one adjustment row) and `test/fixtures/database/v31_damaged/` (that file with the pre-fix v31 rebuild applied) are exercised by `stock_ledger_repair_fixture_test.dart`.
- v44: void refunds — `credit_repayments` is rebuilt (old table renamed away, fresh DDL created, rows copied, index recreated; skipped when already rebuilt) so its CHECK allows a negative row only when the id is `refund:<sale id>`. A void of a credit sale the customer already partly repaid refunds the excess this way after the owner confirms twice (owner decision 2026-12-13); ordinary collections must still be positive.
- v45: average-cost foundation (Phase 1) — additive only: `products.avg_cost_mm`, `sale_items.unit_cost_mm`, `stock_movements.unit_cost_mm`, `stock_operations.source_kind`/`source_id`, and the `profit_tracking_started_at` setting (written once). `_onUpgrade` seeds every product's average from its latest purchase line (direct or posted receipt, converted through `CostMath`) falling back to `bought_price_minor_units`, mirroring `_onCreate`; `DataImporter` re-runs the same seed when restoring a pre-v45 backup. Mirrored server-side by migration `20270113000000_cost_foundation.sql`.
- v43: outbox backoff (SYNC-06) — adds `sync_outbox.next_attempt_at` and `attempt_count` (guarded by `PRAGMA table_info`) and the `sync_outbox_next_attempt` index; fresh installs create them in `CREATE TABLE`. Existing rows keep `attempt_count = 0` and are sent as before.
- v46: collect later (F1) — `sales.collect_later`, the append-only `sale_pickups` ledger (`PICKUP`/`CANCEL` rows in smallest-unit milliunits with refund amount/method, guarded by no-update/no-delete triggers), `picklist_items.sale_item_id` linking auto-picklist lines to their sale line, and a relaxed `stock_movements_restore_requires_deduction` trigger that accepts a void restoration net of earlier CANCEL quantities. Take-now quantity is not a column: it is written as the sale's initial `PICKUP` rows inside `saveSale`'s transaction. Mirrored server-side by migration `20270116000000_collect_later.sql`.
- v47: owner review fixes — `picklist_items.pickup_milliunits` preserves the exact smallest-unit quantity represented by a warehouse list item; `picklist_items.pickup_store_id` remembers the chosen warehouse store for tick-time transfer; `pos_customers.customer_no` stores the server-assigned customer number (nullable offline, shown as "New"); inventory pages use case-insensitive product-name/id keyset ordering. Mirrored server-side by `20270117000000_review_fixes.sql`.
- v48: bulk orders (F2) — `bulk_orders` headers with owner check/release/cancel lifecycle stamps, `bulk_order_lines` with list/unit/workers price snapshots and `unit_cost_mm`, and the append-only `bulk_order_takes` (TAKE/RETURN, posts `BULK_ORDER_TAKE`/`BULK_ORDER_RETURN` stock operations) and `bulk_order_payments` (PAYMENT/REFUND split into items/workers parts) ledgers, all guarded by no-update/no-delete triggers. Mirrored server-side by migration `20270118000000_bulk_orders.sql`.
- v49: shop profile (F3 printing) — additive `shop_profile` table (single row `id = 'shop'`) with the optional printed header fields (name, phone, address, TIN, footer note, logo PNG); owner-only local save, outbox key `shop_profile`, sync pull handler, export/import. Mirrored server-side by migration `20270119000000_shop_profile.sql`.
- v45–v49 summary: v45 average-cost foundation (`avg_cost_mm`, `unit_cost_mm`, `profit_tracking_started_at`), v46 collect-later pickups, v47 owner review fixes (`pickup_milliunits`, `pickup_store_id`, `customer_no`), v48 bulk orders, v49 shop profile. All additive; fresh installs and upgrades build the same shape.
- v50: Round 3 data add-ons — `products.workers_price_minor_units`, `bulk_orders.paid_step_at`/`paid_step_by`, cash-movement void columns, `sales.edited_at`/`edit_count`, and the `sale_revisions` / `sale_payment_changes` ledgers.
- v51: Round 4 — removes the money-tracking tables (`finance_categories`, `finance_entries`) and their outbox rows, drops `cash_movements.source_finance_entry_id` where SQLite supports DROP COLUMN (≥ 3.35, otherwise only nulls it), adds purchase-edit columns/tables (`direct_purchases.edited_at`/`edit_count`, `direct_purchase_lines.workers_price_minor_units`, `purchase_revisions`), `cash_movements.purpose`, `workers_pay_entries`, `bulk_customers` and `bulk_customer_prices`, and repairs take-now picklist line totals.
- v52: Round 5 (faktur) — seeds the fixed customer Berari (`pos_customers.id = 'walk-in'`), numbers every customer without a `customer_no`, adds `faktur_cities` and `bulk_customers.city_id`, rebuilds `bulk_order_takes` (nullable `stock_operation_id`, new kind `LATER`) and adds `bulk_order_payments.group_id`. See "Schema v52" below.
- v53: Round 6 — adds `products.discount_price_minor_units`, six columns on `bulk_orders` (front balance, discount, archived, rest moved), seven void columns on `direct_purchases`, and the fixed customer Home/Giveaway. See "Schema v53" below.
- v54: Salesman — six new tables `salesman_items`, `salesman_item_costs`, `salesman_customers`, `salesman_sales`, `salesman_payments`, `salesman_adjustments`. Mirrored server-side by `20270124000000_salesman.sql`. See "Schema v54" below.

Note: every historical version from v2 upward upgrades to the current schema.
The pre-v6 ordering defect (indexes on `finance_entries` before the `<7` step
created the table) was repaired by gating each index on verified table
existence inside `_createIndexesAndTriggers`; deferred indexes are created by
the later step that creates their table, all inside the same atomic
transaction. `frontend/test/core/database/historical_fixture_migration_test.dart`
exercises every shipped schema version — v2 through v35 plus the reconstructed v5 (v1 predates the first commit; v7, v11, v18, v23 were never released as a schemaVersion) (v1 predates the first commit; v5 is a documented reconstruction) — via genuine and reconstructed fixture files.

**Downgrade protection:** if the on-disk `user_version` is newer than this
build's `schemaVersion`, the open is refused with
`UnsupportedDatabaseVersionException` via sqflite's `onDowngrade` hook —
before `user_version` is rewritten and inside the version transaction, so
the file, its schema and its rows are left untouched. A `.bak` safety copy is
still taken first. The app never auto-downgrades or repairs an unsupported
database; install the newer build (or restore the previous installation) and
open it again. Covered by
`frontend/test/core/database/downgrade_protection_test.dart` and the
`UnsupportedDatabaseVersionView` recovery screen
(`frontend/lib/features/startup/unsupported_database_view.dart`), which shows
the detected/supported schema versions, safety-copy status and recovery
steps — widget-tested in
`frontend/test/features/startup/unsupported_database_view_test.dart`.

**Interrupted migrations:** sqflite runs `onUpgrade` inside one transaction,
so a process killed mid-migration rolls back to the complete previous
schema. Verified by killing a real worker process at three checkpoints
(`interrupted_migration_test.dart` + `tool/db_migration_kill_worker.dart`);
the pure-Dart `package:pos_local_engine/database.dart` entry point exists so
the worker can run under the plain Dart VM.

**Native platforms:** `frontend/integration_test/database_migration_test.dart`
runs the same upgrade/downgrade checks through the real sqflite plugin.
`whole_app_test.dart` next to it opens a shop with a week of work on the
emulator, visits every page, sells by hand, backs up, restores into a second
database, reopens, and then presses 500 times at random.
The CI job `android-database` (emulator) runs both on every push; results are
recorded in `docs/architecture/verification-history.md`. The app ships on
Windows, Android and the web only; the iOS project and its `ios-database` job
were removed on 2026-12-13.

## Backups

`DataExporter` is owner-only and writes a JSON document at the current schema version containing business tables, including sales, void requests, warehouse picklists/items, reusable picklist customers, bulk customers/prices, purchase revisions and workers' pay entries. It omits password hashes/salts and licensing, session and device-identity secrets. The restoring owner keeps the live local credential and other users are locked until the owner resets their passwords. `sync_outbox` and sync cursors are omitted/cleared so restored data is re-synchronized rather than replaying stale queued writes. `DataImporter` is owner-only, validates required fields and owner retention, writes a recovery snapshot first, replaces restored business tables in one transaction, and runs `PRAGMA foreign_key_check` before commit. The file is written from a copy of the database, page by page, so selling goes on meanwhile; Restore also works on a device that already has faktur takes and payments (its append-only triggers are dropped and made again inside the same transaction). Backups at schema versions 6 through the current `schemaVersion` (52) are accepted; v6 rows are normalized to the flexible-quantity shape, legacy finance keys are ignored, void tables are optional only before their introduction, and warehouse tables were introduced at v20/v21.

**Compatibility for older warehouse backups:** new exports contain all three keys: `picklists`, `picklist_items`, and `picklist_customers`. Backups created by the old exporter at schema v20–v24 may lack all three keys because that exporter omitted warehouse data. Such a backup is still accepted, but the importer deliberately preserves the target database's existing warehouse rows rather than deleting them; the missing records cannot be reconstructed from that file. A partial set of warehouse keys is rejected as malformed. Backups from before v20 predate warehouse tables and therefore clear those tables on restore. After a restore the app re-registers the current device row so new sales keep valid foreign keys.
Schema v25 added the inventory foundation; v26 added photo update timestamps;
v27 added explicit POS eligibility and the nullable original-store sale-line
snapshot without rewriting historical sales. Schema v28 exports and restores
`stock_movements` together with `store_inventory`; pre-v28 backups restore an
empty ledger, while a v28 backup missing the ledger is rejected rather than
silently losing idempotency identities. Schema v29 adds
`inventory_sync_conflicts` and v30 adds `inventory_stock_adjustments`; backups
at those versions must carry the corresponding keys or they are rejected, and
older backups restore both tables empty. The exporter learned the remaining
operation/purchase tables at v33: `stock_operations`, `stocktake_lines`,
`direct_purchases` and `direct_purchase_lines` are now exported and restored
(ordered children-before-parents so `stock_movements.operation_id` and the
purchase/line foreign keys hold); a v33 backup missing any of the four keys
is rejected, while pre-v33 backups restore them empty. Schema v34 adds
`product_categories`, the rebuilt `product_images` table with composite PK
`(product_id, image_id)` and the `'primary'` backfill, `products.weight_text`,
`description_text`, `code`, `image_id`, and `stores.code`; a v34 backup
missing any of these keys is rejected, while pre-v34 backups restore them
empty (the `product_images` rebuild is guarded — if the table was absent in
the backup it is created empty on fresh installs).

**Procurement (DB-02/DB-03, schema v32 tables):** the exporter now carries
`suppliers`, `purchase_orders`, `purchase_order_lines`, `purchase_receipts`
and `purchase_receipt_lines`, and `product_images.sort_order` when the column
exists. The importer deletes them children-first (`purchase_receipt_lines`,
`purchase_receipts`, `purchase_order_lines`, `purchase_orders`, `suppliers`)
before the stores/products/users they reference, and inserts them
parents-first. A v32-or-later backup missing any of the five keys is rejected;
a pre-v32 backup restores them empty. Restoring onto a device that already has
a supplier used to fail on the supplier foreign key (the replace deleted
stores, products and users while purchase rows still referenced them) and roll
the whole restore back; that ordering is what fixes it. A pre-v38 backup has
its `pack_units_json` cleared on restore, mirroring the v38 migration step
(assumption A3): the v37 format is indistinguishable from the flipped one.

### Daily backup in Google Drive

`DriveBackup` (`frontend/lib/core/backup/drive_backup.dart`) puts the same file,
gzip-compressed, in the owner's own Google Drive: folder "Wholesale POS
backups", once a day while an owner is signed in on a connected device, newest
30 kept. After a failure it tries again an hour later, and after a week without
a backup the owner gets a message. To restore, download the `.json.gz` from
Drive and pick it in Settings > Restore Data; a restore also forgets the Drive
connection, so connect it again.

The app asks only for `drive.file`: it sees the files it made and nothing else
in that Drive. The connection (a refresh token) is kept in the `settings` table
under `drive_backup` and is never written to a backup; the same goes for the
`actor_grant:*` sign-in grants, which backups before 2026-12-25 still held.
The Google client comes from the build (see `docs/DEVELOPMENT.md`); a build
without it does not show the setting.

## Restore limitation (by design)

The exporter strips licensing and device-identity secrets — `license_code`, `activation_code`, install/hardware UUIDs, and session material are never written to the backup. A restored installation must re-activate the device and users must log in again; this is intentional (Rule S3 in `docs/architecture/architecture-rules.md`) so a backup file cannot be used to clone a license onto another machine.

After a successful restore (UI-04) the app stops its sync loop for the rest of
the process, clears the saved sign-in session and replaces every screen with
"Restore complete. Close and reopen the app." The running app holds caches,
cursors and a session for the database that was just replaced, so it must be
reopened before anything else is recorded or synced.

## Register cash math

Expected cash for an open shift is `opening + cash_sales + deposits - withdrawals - cross_shift_cash_refunds`. `cash_sales` counts only `COMPLETED` cash sales, so a sale rung up and voided in the **same** shift is a pure no-op (it never entered cash sales, and must not be subtracted again). Only voids of a cash sale whose `shift_id` differs from the currently open `voided_shift_id` genuinely reduce the drawer. `getShiftSummary` and `closeShift` use this identical rule so the on-screen figure and the stored `expected_cash_minor_units` always agree.

## Schema v32 — procurement (local)

`suppliers`, `purchase_orders`, `purchase_order_lines`,
`purchase_receipts`, `purchase_receipt_lines`; `stock_operations.kind`
gains `PURCHASE_RECEIPT`. Quantities are milliunits, money minor units.
`received_milliunits <= ordered_milliunits` is a CHECK; one receipt line
per order line per receipt (UNIQUE). Cloud counterparts land in
`20261220000000_procurement_sync.sql`.

## Schema v33 — direct purchases (local)

`direct_purchases` (store, payment method `CASH`/`BANK`/`LOAN`, notes,
`POSTED` status, purchaser, timestamps) and `direct_purchase_lines`
(product id plus `product_name`/`unit` snapshots, positive
`quantity_milliunits`, non-negative `unit_cost_minor_units`, unique
`line_no` per purchase). A direct purchase is an immediate buy-and-stock
transaction: `SqfliteDirectPurchaseRepository.createPurchase` writes the
header, lines, a POSTED `stock_operations` row (`dp-<purchaseId>`,
kind `PURCHASE_RECEIPT`), the deterministic `{opId}:mv:{seq}` movements,
balance updates, audit and the sole `direct_purchase` outbox entry — all
in one transaction. Caller-supplied `purchaseId` makes retries
idempotent: replay compares the COMPLETE purchase identity — header
(store, method, trimmed notes, purchaser) plus every line in `line_no`
order on product, quantity and unit cost — and any difference is an
idempotency conflict, never silent success. `purchased_at` is generated
at post time and name/unit snapshots are catalogue-derived, so neither
is part of the local request identity (the cloud apply additionally
validates the snapshot fields its payload carries). Before the transaction opens the full request is also written
to the `settings` table under `pending_direct_purchases` (same convention
as `pending_owner_actions`), so an app restart can distinguish a
committed purchase from one that never posted via
`recoverPendingPurchases()`. Recovery is read-only: committed intents are
reported on every pass until the owning flow delivers the outcome and
calls `discardPendingPurchase`, so a crash between commit and UI
acknowledgement is never lost or duplicated; the record travels with JSON
backups through the `settings` export. Cloud counterparts land in
`20261222000000_direct_purchase_sync.sql`.

## Schema v34 — multi-image, categories, weight/description, store code

- `product_images` rebuilt to composite PK `(product_id, image_id)` with
  legacy rows backfilled `image_id = 'primary'`, `sort_order = 0`. Fresh
  installs create the same composite-PK table directly via
  `_createProductImagesTable`. The hero image (`sort_order = 0`) mirrors
  `image_id` onto `products.image_id`.
- New `product_categories` table (id PK, name, archived, created_at,
  updated_at) for user-defined category labels with soft archive.
- `products.weight_text` (nullable TEXT), `description_text` (nullable TEXT)
  for free-form specifications.
- `products.code` added nullable-UNIQUE, backfilled `code = id WHERE code IS NULL`
  so every pre-v34 row gets a stable stand-in; fresh installs carry NOT NULL.
- `products.image_id` added nullable TEXT for the hero image reference.
- `stores.code` added nullable TEXT, backfilled `code = id WHERE code IS NULL`,
  plus partial unique index `stores_code_unique ON stores(code) WHERE code IS NOT NULL`.
- Exporter/importer: `product_categories` key added; `product_images` exports
  composite-PK rows with `image_id` and `sort_order`; restores write the
  same shape. `stores.code` is exported and restored; the importer recreates
  the partial unique index on fresh installs. All v34 additions are additive
  ALTERs and new tables — existing rows are untouched.

## Schema v50 (Round 3 data)

- `products.workers_price_minor_units INTEGER NOT NULL DEFAULT 0 CHECK (>= 0)` —
  owner-set price per biggest unit; smaller units take a proportional share.
- `bulk_orders.paid_step_at` / `paid_step_by` — one-way Paid confirmation;
  Release requires both Check and Paid.
- `cash_movements` void columns: `void_status`, `void_reason`,
  `void_requested_by`, `void_requested_at`, `voided_by`, `voided_at`.
  APPROVED voids are excluded from every drawer balance.
- `sales.edited_at` and `edit_count`; immutable `sale_revisions` and
  `sale_payment_changes` ledgers record every completed sale edit. Both are
  tenant-scoped exactly like `sale_payments`: PK `(customer_id, id)`, FKs to
  the tenant and the sale, `received_at` pull cursor, RLS enabled with the
  same grant shape. `pos_sale_edit_apply_core` performs the edit on the
  server (recomputes from lines + payments, posts the stock difference as a
  `SALE_EDIT` adjustment, is idempotent per revision).
- `pos_register_day(uuid, date)` / `pos_register_days(uuid, date, date)`
  return the Addis calendar-day register with the local RegisterDay field
  set; `drawer_end(d) = drawer_start(d+1)` by construction.
- `sync_outbox` gains the immutable `sale_edit` entity, carrying the revision,
  payment deltas and stock operation payload in one non-mutable row.

## Round 3 finish (schema v50 additions, no new tables)

- `pos_sale_edit_apply_core` now writes `quantity_text` with the billed unit
  using `trim_scale` (e.g. `1 Piece`, `12.5 kuntal`); the local engine writes
  the same text.
- `pos_pickup_cancel_core` may consume the whole waiting quantity; the part
  above what is still free is taken out of untaken `picklist_items` in the
  same transaction, tombstoning zero lines and touching the picklist header.
- `get_sale_revisions` (pos-api action) reads the existing `sale_revisions`
  ledger; no schema change.

## Schema v51 (Round 4 data)

- Money tracking is removed: `finance_categories` and `finance_entries` are
  dropped, their `sync_outbox` rows are deleted, and
  `cash_movements.source_finance_entry_id` is nulled and dropped where the
  SQLite version allows it (3.35.0+). Old JSON backups that carry finance keys
  still import: the importer ignores them.
- Purchase edits (G1): `direct_purchases.edited_at` / `edit_count`,
  `direct_purchase_lines.workers_price_minor_units`, and the immutable
  `purchase_revisions` table (one row per edit: old/new lines, stores, editor,
  timestamp).
- Workers' pay (H1): `cash_movements.purpose` (`WORKERS_PAY` payout rows are
  excluded from register debits) and the `workers_pay_entries` ledger
  (`PURCHASE`, `PURCHASE_EDIT`, `BULK_LOAD`, `BULK_RETURN`, `PAYOUT`,
  `PAYOUT_VOID`).
- Bulk-order customer list and price list (I1): `bulk_customers` (one live row
  per `customer_id`, backfilled from existing non-walk-in bulk orders) and
  `bulk_customer_prices` (one live price per customer + product, per biggest
  unit). Both outbox entities are `bulk_customer` and `bulk_customer_price`.
- Mark Paid is the only step that stamps `checked_at` / `checked_by` and line
  `unit_cost_mm`; `release` requires `paid_step_at`.

## SQL that every Android can read

On a phone the database program comes with Android: SQLite 3.9 on Android 7,
3.22 on Android 10, 3.32 on Android 13. Windows and the tests bring a new one.
So the local SQL uses no `ON CONFLICT ... DO UPDATE`, `UPDATE ... FROM`,
`RETURNING`, window or json functions, and `DROP COLUMN` only behind a version
check; `test/core/database/old_android_sql_test.dart` looks for all of them but
`UPDATE ... FROM`. Android 7 also refuses `LOWER()` in an index: `_uniqueName` then uses
`COLLATE NOCASE`, the same rule for these names. The CI job `android-database`
runs on Android 7 and 14.

## Schema v54 (Salesman)

`_applySalesman` adds six tables and touches no existing one. Loads sold
through the Salesman are apart from the shop: they never enter `products`,
stock, the register, sales reports or the dashboard.

- `salesman_items`: one load each. The same name again is a new row with the
  next `batch_no` (shown as "sugar 2").
- `salesman_item_costs`: the bought price, keyed by the item id. It is a table
  of its own so it can be kept from everyone but the owner: a device without an
  owner's live grant never receives it (see `docs/CLOUD_SYNC.md`).
- `salesman_customers`: names typed on a sale, separate from `pos_customers`.
- `salesman_sales`: one item, one customer, quantity and price. Its state is
  its stamps: `released_at`, `given_at`, `cancelled_at`, `archived_at`.
- `salesman_payments`: append-only, `CASH` or `BANK`; not shop register money.
- `salesman_adjustments`: append-only corrections of a load, with a reason.

What is left, what is sold, profit and what is not paid yet are derived
(`pos_core/salesman.dart`), never stored.

The same step repairs what older versions left behind:

- the places where the sync stopped (`sync_cursor.%`, `sync_orphan_strikes.%`)
  are cleared, so the shop is read once more from the start: older versions
  stepped over rows they could not read;
- money that names a drawer (`shift_id`) this device forgot moves to the newest
  drawer (`_adoptLostShifts`); the Register left it out before.

## Schema v53 (Round 6)

`_applyRound6` only adds columns (each guarded by `PRAGMA table_info`) and one
fixed customer. Existing rows stay as they are.

- `products.discount_price_minor_units`: price per biggest unit for a discount
  faktur. NULL means the normal price is used.
- `bulk_orders`: `front_balance_minor_units` (የፊት ቀሪ, typed on the faktur; part
  of its total, never revenue, cost or profit), `is_discount`, `archived_at` /
  `archived_by` (history), `rest_moved_at` / `rest_moved_by` (the unpaid rest
  continues on a new faktur).
- `direct_purchases`: `void_status` (`PENDING` / `APPROVED` / `REJECTED`),
  `void_request_id`, `void_reason`, `void_requested_by` / `_at`,
  `void_decided_by` / `_at`. A voided purchase gets `status = 'VOIDED'`; its
  stock leaves again and the average cost is worked out without it.
- `pos_customers.id = 'giveaway'` (Home/Giveaway), fixed like Berari. Its sales
  have price 0, no payment and a reason on every line. Their cost is shown on
  its own line, "Given away", and lowers the profit.

`bulk_customer_prices` stays in the file for old backups but nothing reads it.

## Schema v52 (Round 5: faktur and Berari)

All steps run in `_applyRound5` (fresh installs and upgrades), in this order:

- **Berari (B1):** the walk-in customer is one fixed row, `id = 'walk-in'`,
  `name = 'Berari'`. It has no phone and no credit, and nobody (the owner
  included) can rename or delete it. The step repairs an older row and queues
  one `pos_customer` outbox entry when it changed something; it runs again after
  a JSON restore.
- **Customer numbers (A10):** rows without `customer_no` get the next number,
  Berari first, then by `created_at`, `id`.
- **Cities (C3):** `faktur_cities` (unique live name, soft delete) and
  `bulk_customers.city_id`.
- **Takes (C4):** `bulk_order_takes` is rebuilt so `stock_operation_id` may be
  null and `kind` allows `LATER` (left for pickup). Rows and append-only
  triggers are kept.
- **Payments (C7):** `bulk_order_payments.group_id` joins the rows of one
  payment that was split over several fakturs.

A faktur is a bulk order in the UI only; table, column and entity names stay
`bulk_*`. Stock leaves when a faktur is created (a stock
operation with `source_kind = 'BULK_ORDER_RESERVE'`, synced as
`bulk_order_reserve`, see `docs/CLOUD_SYNC.md`); giving
goods and leaving them for pickup move no stock. Faktur debt is never part of
the customer credit balance. This replaces the v48/v50/v51 text that says stock
leaves on a take, that release needs the Paid step, and that unpaid items join
the receivables.
