# pos-api Endpoint Inventory

All actions POST to `/functions/v1/pos-api` with `{"action":"<name>","payload":{...}}`. Four actions (`login`, `setup_owner`, `has_users`, `issue_actor_grant`) accept unauthenticated transport; `issue_actor_grant` still requires password and signed-license verification.

## Auth Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `login` | POST | ❌ | Issue JWT |
| `setup_owner` | POST | ❌ | Bootstrap first user |
| `has_users` | POST | ❌ | Tenant probe |
| `issue_actor_grant` | POST | ❌ | Password + license verified device grant for sync |
| `change_password` | POST | AUTH | Rotate own secret |

## Catalog Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `list_products` | POST | POS | Paginated catalogue; POS-only rows omit purchase price; `avg_cost_mm` is stripped unless the actor is OWNER or holds `cost_profit` |
| `save_product` | POST | INVENTORY | Upsert product |
| `update_product` | POST | INVENTORY | Partial update; sent `pack_units_json` goes through `pos_update_product_unit_chain`, which keeps the biggest-unit count of stocked products via ledger adjustments (409 while an open stocktake lists the product) |
| `deactivate_product` | POST | INVENTORY | Deactivate product |
| `reactivate_product` | POST | INVENTORY | Reactivate product |

## Inventory Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `list_sellable_stores` | POST | POS | Live stores explicitly enabled for direct POS deduction |
| `search_pos_products` | POST | POS | Active products and on-hand stock for one eligible store; excludes purchase prices |
| `list_stores` | POST | INVENTORY | Manageable tenant stores |
| `create_store` | POST | INVENTORY | Create a store |
| `set_store_pos_deduction` | POST | INVENTORY | Explicitly classify a store for ordinary direct POS deduction |
| `delete_store` | POST | INVENTORY | Delete an empty store |
| `list_inventory` | POST | INVENTORY | Per-store inventory balances; `avg_cost_mm` stripped without `cost_profit` |
| `create_inventory_product` | POST | INVENTORY | Create a product with initial store stock |
| `save_product_image` | POST | INVENTORY | Save a product image (v34: composite PK customer_id,product_id,image_id; up to 5 images; hero mirrors image_id onto products.image_id) |
| `list_inventory_conflicts` | POST | OWNER_ONLY | List persisted inventory conflicts |
| `resolve_inventory_conflict` | POST | OWNER_ONLY | Record an audited reconciliation decision |
| `stock_adjust` | POST | INVENTORY | Post a signed adjustment (`ADJUSTMENT_IN/OUT`) for one store and product; returns the operation aggregate |
| `stock_transfer` | POST | INVENTORY | Move stock between two live stores (`TRANSFER_OUT` + `TRANSFER_IN`, destination row created when needed) |
| `stocktake_start` | POST | INVENTORY | Open a DRAFT stocktake; each line snapshots the live on-hand |
| `stocktake_confirm` | POST | INVENTORY | Post a DRAFT stocktake through `pos_confirm_stocktake` (refused with 409 when stock moved after the count; a retry of a posted one is a no-op) |
| `stocktake_cancel` | POST | INVENTORY | Cancel a DRAFT stocktake |
| `list_stock_movements` | POST | INVENTORY | Movement ledger, newest first, with sale context; filters store/product/kind/from/to, `offset` + `limit` (max 500); `unit_cost_mm` stripped without `cost_profit` |
| `list_stock_operations` | POST | INVENTORY | Stock operations with their lines and movements (max 200); movement `unit_cost_mm` stripped without `cost_profit` |
| `list_low_stock` | POST | INVENTORY | Products at or below their reorder threshold, per live store |

Web stock operations (web/app parity, 2026-12-13): the write actions build
the same `{stock_operation, stocktake_lines, stock_movements}` aggregate a
native till pushes and post it through `pos_apply_stock_operation` in one
statement, so the browser and the app share one ledger writer and the same
rules and messages as `SqfliteStockOperationsRepository`.

Store eligibility is fail-closed: `stores.pos_direct_deduction` defaults to false,
and store names, IDs, and balances are never used to infer warehouse behavior.
The two lookup actions grant no catalogue, stock, or store-management capability.

## Procurement Module

| Action | Method | Auth | Description |
| -------- | -------- | ------ | ------------- |
| `list_suppliers` | POST | INVENTORY or PURCHASED | Suppliers by name; `query` matches name/phone/contact, `include_archived` |
| `get_supplier` | POST | INVENTORY or PURCHASED | One supplier (404 when missing) |
| `save_supplier` | POST | INVENTORY | Create (no `id`) or edit a supplier through `pos_web_save_supplier`: unique name, no edits while archived |
| `set_supplier_archived` | POST | INVENTORY | Archive or unarchive a supplier |
| `list_purchase_orders` | POST | INVENTORY or PURCHASED | Orders with lines, newest submitted/created first; filters `supplier_id`, `status`, `offset` + `limit` (max 500) |
| `get_purchase_order` | POST | INVENTORY or PURCHASED | One order with its lines |
| `save_purchase_order` | POST | INVENTORY | Create a DRAFT (no `id`) or restate a DRAFT's header and lines through `pos_web_save_purchase_order`; a product that stays keeps its line id |
| `submit_purchase_order` | POST | INVENTORY | DRAFT to ORDERED (needs at least one line) |
| `cancel_purchase_order` | POST | INVENTORY | Cancel any order that is not cancelled or fully received; optional `reason` is audited |
| `post_purchase_receipt` | POST | INVENTORY | Receive order lines into a store through `pos_apply_purchase_receipt`; quantities convert through the product's unit chain; without `receipt_id` the native idempotency key is derived, so a retry returns the first receipt |
| `list_purchase_receipts` | POST | INVENTORY or PURCHASED | Receipts with lines; filters `id`, `order_id`, `store_id` |
| `create_direct_purchase` | POST | INVENTORY | Buy-and-stock with no supplier or order through `pos_apply_direct_purchase`; a retry with the same `purchase_id` returns the stored purchase |
| `list_direct_purchases` | POST | INVENTORY or PURCHASED | Direct purchases with lines, newest first |
| `get_direct_purchase` | POST | INVENTORY or PURCHASED | One direct purchase (`purchase: null` when missing) |
| `last_purchase_cost` | POST | INVENTORY or PURCHASED | `cost_mm` per smallest unit of the newest purchase line for `product_id` across direct purchases and receipts; with no purchase history it falls back to the product's bought price converted by the biggest-unit factor (`null` only when neither exists); powers purchase price pre-fill |

Web procurement (web/app parity, 2026-12-13): suppliers and purchase orders
are written by the `pos_web_*` functions (migration 20270112), which hold the
rules and messages of the native repositories in one transaction. Receipts and
direct purchases build the aggregate a native till pushes and call the same
apply functions as sync, so stock moves through the one ledger writer.

## Sales Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `insert_sale` | POST | POS | Record a sale; inventory lines deduct atomically |
| `search_sales` | POST | HISTORY / REGISTER_HISTORY | Filtered history query |
| `next_receipt_number` | POST | POS | Atomic counter increment |
| `void_sale` | POST | OWNER_ONLY | Finalize void and restore original-store stock once. If the customer already repaid part of a credit sale, answers 409 `REFUND_REQUIRED` with `refund_minor_units` until `refund_confirmed: true` is sent; then the excess is refunded (20270109) |
| `request_void` | POST | POS / HISTORY / REGISTER_HISTORY | Cashier submits void request |
| `list_void_requests` | POST | OWNER_ONLY | Hydrated pending requests for owner |
| `approve_void` | POST | OWNER_ONLY | Approve request and restore stock; same `refund_confirmed` rule as `void_sale` |
| `reject_void` | POST | OWNER_ONLY | Reject request without stock changes |

`insert_sale` reports `inventory_status` as `MANUAL`, `APPLIED`, `CONFLICT`,
or `UNRECONCILED`. If the sale was preserved but its stock deduction was rejected
or remains incomplete, the response is HTTP 409 with the sale `id` and durable
`conflict_ids`; callers must not report inventory synchronization as successful.

Web/app parity (2026-12-13): after the sale commits, `insert_sale` writes the
same automatic warehouse picklist a native till makes when a line deducts from
a store with `auto_picklist` on (`modules/sales/auto_picklist.ts`). The list id
is `auto:<sale id>` and each line `auto:<sale item id>`, so a retried call adds
nothing; quantities and unit labels follow the native rule (a whole number of
billed units keeps the billed unit, a fraction becomes the smallest unit
rounded up). A failure to write the list is logged and never undoes the sale.
Native sales arrive through `sync` with the list the till already made.

## Credit Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `list_credit_customers` | POST | POS | Credit customer directory (includes `customer_no`) |
| `list_credit_customer_credits` | POST | POS | Every customer with their derived balance |
| `credit_customer_balance` | POST | POS | One customer's debt / repaid / outstanding |
| `save_credit_customer` | POST | POS | Create or rename a credit customer; returns `warning` when the phone matches another customer |
| `delete_credit_customer` | POST | OWNER_ONLY | Soft-delete a customer whose balance is zero |
| `list_credit_repayments` | POST | POS | Repayment ledger, newest first |
| `record_credit_repayment` | POST | POS | Collect cash and/or bank against a debt |

Balances are always derived (`SUM(LOAN sale_payments on COMPLETED sales) −
SUM(credit_repayments)`), never stored. `delete_credit_customer` returns HTTP
409 `"This customer still owes money. Settle the balance first."` when the
outstanding figure is non-zero — a debtor must not vanish from the
receivables list. `record_credit_repayment` refuses an amount above the
outstanding balance and, for a cash collection, needs an open shift to put
the drawer leg on. Customer numbers are assigned by the database trigger
(`pos_customers_assign_no`); duplicate phones do not block the save, they
return `warning` naming the existing customer number and name.

## Pickups Module (F1 collect later)

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `list_waiting_pickups` | POST | PICKUPS | Collect-later sales with per-line Ordered/Collected/Cancelled/Waiting/At-warehouse |
| `record_pickup` | POST | PICKUPS | Append PICKUP rows for collected quantities (free waiting, net of at-warehouse) |
| `send_pickup_to_warehouse` | POST | PICKUPS | Create a PENDING warehouse picklist for free waiting quantity at a chosen warehouse store |
| `pickup_history` | POST | PICKUPS | Append-only PICKUP/CANCEL history for one sale |
| `cancel_pickup_remainder` | POST | OWNER_ONLY | Cancel waiting quantity: stock back, refund/credit returned |
| `swap_collect_later` | POST | OWNER_ONLY | Cancel + replacement collect-later sale in one transaction |

All pickup actions are thin wrappers over the `SECURITY DEFINER` RPCs in
migrations `20270116000000_collect_later.sql` and
`20270117000000_review_fixes.sql` (`pos_list_waiting_pickups`,
`pos_record_pickup`, `pos_cancel_pickup_remainder`,
`pos_swap_collect_later`, `pos_send_pickup_to_warehouse`,
`pos_toggle_picklist_pickup_item`); the tenant comes from the verified caller
and EXECUTE is revoked from PUBLIC/anon/authenticated. Quantities are
smallest-unit milliunits. `cancel_pickup_remainder` returns
`{refund_minor}`; `swap_collect_later` returns
`{refund_minor, new_sale_id, new_receipt_number}` and takes
`initial_pickups` so the replacement's take-now PICKUP rows commit in the
same transaction. `send_pickup_to_warehouse` returns `{picklist_id}` and
only accepts a live store with `auto_picklist` and `pos_direct_deduction`.
Ticking a collect-later picklist line through `toggle_picklist_item` calls
`pos_toggle_picklist_pickup_item`, which records the exact `PICKUP` and
posts the warehouse-to-counter `TRANSFER` when the stores differ. The OWNER
check runs inside the RPC as well as at the gateway.

## Bulk Orders Module (F2)

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `list_bulk_orders` | POST | BULK_ORDERS (entry) or BULK_ORDERS_TAKE (worker) | Paginated list of orders with items/workers paid/balance |
| `get_bulk_order` | POST | BULK_ORDERS (entry) or BULK_ORDERS_TAKE (worker) | One order with lines, takes, payments, and `pos_bulk_order_json` totals |
| `save_bulk_order` | POST | BULK_ORDERS (entry) | Create or edit order/lines; lines get `unit_cost_mm` when checked |
| `check_bulk_order` | POST | OWNER_ONLY | Owner check: freezes order, stamps costs on lines |
| `uncheck_bulk_order` | POST | OWNER_ONLY | Owner uncheck: unfreezes order, clears cost stamps |
| `release_bulk_order` | POST | OWNER_ONLY | Owner release: order becomes takable, payments allowed |
| `unrelease_bulk_order` | POST | OWNER_ONLY | Owner unrelease: order no longer takable, payments blocked |
| `take_bulk_order_line` | POST | BULK_ORDERS_TAKE (worker) | Tick released order line: append TAKE row, post `BULK_ORDER_TAKE` stock operation |
| `untake_bulk_order_line` | POST | OWNER_ONLY | Untake line: append RETURN row, post cost-bearing `BULK_ORDER_RETURN` stock operation |
| `pay_bulk_order` | POST | OWNER_ONLY | Record payment/refund split into items/workers parts; drawer nets CASH |
| `cancel_bulk_order_lines` | POST | OWNER_ONLY | Cancel selected lines: increase `cancelled_milliunits`, refund paid portion. Without `lines` the whole order is cancelled; an empty or invalid `lines` list is refused |
| `bulk_orders_report` | POST | REPORTS | Revenue lines for a date range (checked orders count) |

All bulk-order actions are thin wrappers over the `SECURITY DEFINER` RPCs in
migration `20270118000000_bulk_orders.sql` (`pos_bulk_order_save`,
`pos_bulk_order_check`, `pos_bulk_order_release`, `pos_bulk_order_take`,
`pos_bulk_order_untake`, `pos_bulk_order_pay`, `pos_bulk_order_cancel_lines`,
`pos_list_bulk_orders`, `pos_bulk_order_json`, `pos_bulk_orders_report`);
the tenant comes from the verified caller and EXECUTE is revoked from
PUBLIC/anon/authenticated. Quantities are smallest-unit milliunits; prices
are minor units. `pay_bulk_order` requires an open shift for CASH
(`pos_bulk_order_pay` resolves the actor's open shift like the local repo).
`take_bulk_order_line` requires a released open order and remaining untaken
quantity; untake requires a prior take. The owner checks run inside the RPCs
as well as at the gateway. Items/workers paid and balances are derived from
the append-only `bulk_order_payments` ledger via `BulkOrderMath` (Dart) or
`pos_bulk_order_json` (SQL); nothing stores a running total.

## Settings Module (F3 shop profile)

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `get_shop_profile` | POST | any signed-in user (empty feature list) | Read the optional printed shop header (name, phone, address, TIN, footer note, logo) |
| `save_shop_profile` | POST | OWNER_ONLY | Save the shop header; non-owner sync pushes are rejected (`OWNER_AUTH_REQUIRED`) |

Backed by `pos_get_shop_profile` / `pos_save_shop_profile` and the
`shop_profile` branch of `pos_sync_apply_inventory_base` in migration
`20270119000000_shop_profile.sql`.

## Register Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `open_shift` | POST | REGISTER | Start a shift |
| `close_shift` | POST | REGISTER | End a shift with cash count |
| `get_shift` | POST | REGISTER | Current shift status |
| `ensure_shift` | POST | REGISTER | Auto-open if closed |
| `add_cash_movement` | POST | REGISTER | Record deposit/withdrawal |
| `list_cash_movements` | POST | REGISTER_HISTORY | Shift cash ledger |
| `register_snapshot` | POST | REGISTER | Mid-shift snapshot |
| `shift_summary` | POST | REGISTER | End-of-shift reconciliation |
| `shift_history` | POST | REGISTER_HISTORY | Cross-shift history |

## Finance Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `finance_categories` | POST | FINANCE | All categories |
| `finance_deleted_categories` | POST | FINANCE | Recycled categories |
| `finance_summaries` | POST | FINANCE | Category summaries |
| `finance_create_category` | POST | FINANCE | Add income/expense bucket |
| `finance_rename_category` | POST | FINANCE | Update name |
| `finance_delete_category` | POST | FINANCE | Soft-delete |
| `finance_restore_category` | POST | FINANCE | Restore from recycle bin |
| `finance_permanently_delete_category` | POST | FINANCE | Hard-delete category |
| `finance_add_entry` | POST | FINANCE | Create PENDING entry |
| `finance_update_entry` | POST | FINANCE | Edit pending entry |
| `finance_mark_completed` | POST | FINANCE | Move to COMPLETED |
| `finance_delete_entry` | POST | FINANCE | Soft-delete entry |
| `finance_search_entries` | POST | FINANCE | Paginated filtered list |
| `finance_person_totals` | POST | FINANCE | Per-person totals |

## Warehouse Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `create_picklist` | POST | WAREHOUSE | New picklist with items |
| `update_picklist_items` | POST | WAREHOUSE | Bulk update quantities |
| `update_picklist_item` | POST | WAREHOUSE / WAREHOUSE_FILL | Single-line edit |
| `delete_picklist_item` | POST | WAREHOUSE / WAREHOUSE_FILL | Remove a line |
| `delete_picklist` | POST | WAREHOUSE / WAREHOUSE_FILL | Cancel entire picklist |
| `toggle_picklist_item` | POST | WAREHOUSE / WAREHOUSE_FILL | Toggle received state |
| `list_picklists` | POST | WAREHOUSE / WAREHOUSE_FILL | Paginated, filterable |
| `get_picklist_items` | POST | WAREHOUSE / WAREHOUSE_FILL | Detail + items |
| `get_customers` | POST | WAREHOUSE | Supplier/customer directory |
| `add_customer` | POST | WAREHOUSE | Add contact |

## Reporting Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `dashboard_summary` | POST | DASHBOARD | KPI tiles |
| `revenue_trend` | POST | DASHBOARD | Time-series chart data |
| `report_summary` | POST | REPORTS | Detailed report |
| `report_profit_summary` | POST | REPORTS **and** COST_PROFIT | Cost-aware profit for a period (revenue, cost, gross, stock loss, net, margin) |
| `report_profit_by_day` | POST | REPORTS **and** COST_PROFIT | The same figures per local business day |
| `report_item_profit` | POST | REPORTS **and** COST_PROFIT | Per-product quantity, revenue, cost and profit (sort, limit) |
| `report_inventory_value` | POST | REPORTS **and** COST_PROFIT | Stock value at the average cost, with the missing-cost count |
| `report_stock_losses` | POST | REPORTS **and** COST_PROFIT | Adjustment and stocktake write-offs; a transfer is never a loss |
| `list_audit` | POST | AUDIT | Audit log with filters |

## Users Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `list_users` | POST | USERS | Tenant users |
| `create_user` | POST | OWNER_ONLY | Add staff member |
| `set_user_permissions` | POST | OWNER_ONLY | Toggle feature access |
| `set_user_phone` | POST | OWNER_ONLY | Update contact number |
| `reset_password` | POST | OWNER_ONLY | Reset credentials |
| `set_user_active` | POST | OWNER_ONLY | Activate/deactivate |
| `delete_user` | POST | OWNER_ONLY | Delete or retain user history |

## Licensing Module

| Action | Method | Requires Auth | Summary |
| -------- | ------ | ------------ | ------- |
| `list_devices` | POST | OWNER_ONLY | List device seats |
| `deactivate_device` | POST | OWNER_ONLY | Revoke a device seat |
| `reactivate_device` | POST | OWNER_ONLY | Reactivate a deactivated device (the activation code alone cannot) |

---

## Action Count Summary

| Module | Public | Feature/self-service | Owner-only | Total |
| -------- | ------ | -------------------- | ------------ | ----- |
| auth | 4 | 1 | 0 | 5 |
| catalog | 0 | 5 | 0 | 5 |
| inventory | 0 | 21 | 4 | 25 |
| procurement | 0 | 15 | 0 | 15 |
| sales | 0 | 5 | 4 | 9 |
| register | 0 | 9 | 0 | 9 |
| finance | 0 | 14 | 0 | 14 |
| warehouse | 0 | 10 | 0 | 10 |
| credit | 0 | 6 | 1 | 7 |
| pickups | 0 | 5 | 2 | 7 |
| bulk_orders | 0 | 5 | 7 | 12 |
| settings | 0 | 1 | 1 | 2 |
| reporting | 0 | 9 | 0 | 9 |
| users | 0 | 1 | 6 | 7 |
| licensing | 0 | 0 | 3 | 3 |
| **Total** | **4** | **107** | **28** | **139** |

OWNER_ONLY actions reject non-owner roles with HTTP 403 `"Owner access required."`.
POS, INVENTORY, and the other uppercase labels denote feature gates rather than
authenticated-only access. `change_password` is the sole authenticated self-service
action without a feature gate.

**Cost visibility (`cost_profit`):** `cost_profit` is a data-visibility tick,
not an action gate — it never appears in `ACTION_FEATURES`. Instead every read
that can carry a cost field strips `avg_cost_mm` (product rows, inventory page
items, low-stock products) and `unit_cost_mm` (sale items via `hydrateItems`,
stock movements and operation aggregates) unless the actor is OWNER or holds
the tick (`Ctx.canSeeCosts`). On reads, purchase-price fields
(`bought_price_minor_units`, purchase/receipt line costs) keep their existing
`inventory`/`purchased` gates. On writes, `bought_price_minor_units` is a cost
field: `save_product` drops it and the create RPCs / product sync upsert store
0 (or keep the stored value on update) unless the actor is OWNER or holds
`cost_profit` — enforced in pos-api and again inside
`pos_create_inventory_product{,_multi}` / `pos_sync_apply_inventory_base`
(migration `20270114000000_cost_visibility.sql`).

## Round 3 actions (schema v50)

- `edit_sale` — any actor with the `pos` feature; rewrites a completed sale
  through `pos_sale_edit_apply_core`. The server recomputes totals from the
  supplied lines and never trusts client totals.
- `request_cash_void` — cashier or owner; records a PENDING request, or an
  immediate APPROVED decision when the caller is the owner.
- `approve_cash_void` — OWNER_ONLY; backs the Register "Waiting for you" flow.
- `reject_cash_void` — OWNER_ONLY; keeps the movement in drawer totals.

All four are JWT actions only. Approve/reject are listed in `OWNER_ONLY` and
their SQL functions revoke EXECUTE from `anon`/`authenticated`.

### `get_sale_revisions` (Round 3 finish)

Returns the immutable edit history of one sale, oldest first.

- **Feature:** JWT `pos` action; no `OWNER_ONLY` entry.
- **Authorization:** the caller must be the shop owner or the cashier who
  recorded that sale. Both the `sales` lookup and the `sale_revisions` query
  are scoped to the tenant (`ctx.customerId`) from the JWT, so a cashier from
  another shop cannot read a revision even with a guessed sale id.
- **Request:** `{ "sale_id": "..." }` (required, non-empty).
- **Response:** `{ "ok": true, "revisions": [...] }`. Each revision carries
  `revision_no`, `kind`, `before_json`, `after_json`, `note`, `edited_at` and
  `edited_by_name` (the editor's username joined from `pos_users`).
- **Errors:** `400` when `sale_id` is missing; `404` when the sale does not
  exist in this tenant; `403` when a cashier asks for another cashier's sale.

### `rename_store` (Round 3 finish)

Renames a live store without touching its stock or history.

- **Feature:** JWT `inventory` action.
- **Request:** `{ "id": "...", "name": "..." }`; names are trimmed and must
  be non-empty.
- **Behaviour:** rejects a duplicate name among live stores of the same
  tenant (including an escaped `LIKE` check), updates `name` / `updated_at`,
  writes a `STORE_RENAMED` audit row, and returns the updated store.
- **Parity:** `SqfliteInventoryRepository.renameStore` (native, outbox
  enqueued) and `CloudInventoryRepository.renameStore` (web) call the same
  contract method; the local and server duplicate checks agree.

### Register read aliases

`register_day`, `register_days`, `shift_history` and `list_cash_movements`
accept either the `register_history` or the shorter `register` feature tick.
This lets a cashier with only the register tick open the day drill-down; write
actions and owner decisions keep their original gates.
