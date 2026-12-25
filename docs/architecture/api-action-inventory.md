# Stage 8: Supabase Backend API Action Inventory

**Generated:** 2026-11-21

**Updated (POS inventory, 2026-11-28):** narrow cashier lookup actions and explicit store eligibility.
**Source:** `backend/supabase/functions/pos-api/` (post-modularization)
**Updated (Stage 2, 2026-11-24):** the modular router is now the live
production entry point; see "Production request path" below.

---

## Summary

| Category | Actions | Module |
| ---------- | --------- | -------- |
| Auth (5 of them without a session) | 6 | modules/auth |
| Products / Catalog | 5 | modules/catalog |
| Inventory / POS lookup / conflicts / images / categories / stock operations | 26 | modules/inventory |
| Procurement (suppliers, purchase orders, receipts, direct purchases) | 23 | modules/procurement |
| Sales | 11 | modules/sales |
| Register / Shifts | 16 | modules/register |
| Warehouse / Picklists | 10 | modules/warehouse |
| Customers / Credit | 3 | modules/credit |
| Pickups / Collect later (F1) | 8 | modules/pickups |
| Faktur, its customers and cities | 20 | modules/bulk_orders |
| Salesman | 11 | modules/salesman |
| Settings / Shop profile (F3) | 2 | modules/settings |
| Reporting | 9 | modules/reporting |
| Users | 7 | modules/users |
| Devices / Licensing | 3 | modules/licensing |
| **Total** | **160** | |

> Counts match the `ACTIONS` dispatch table and `PUBLIC_ACTIONS` in
> `index.ts`: 5 public + 113 feature/self-service + 42 owner-only = 160.
> `docs/api/pos-api.md` carries the same totals and the per-module action
> tables.

## Production request path (Stage 2)

`index.ts` is a ~210-line router — no action logic remains in it:

```text
POST /functions/v1/pos-api
  -> index.ts handleRequest(): OPTIONS/405/JSON guards
  -> PUBLIC_ACTIONS: login | setup_owner | has_users   (shared/auth.ts)
  -> verifyJwt (HMAC-SHA256, POS_API_JWT_SECRET)
  -> checkAuthorization (shared/authorization.ts):
       loadActiveUser -> token_version revocation -> OWNER_ONLY -> ACTION_FEATURES
  -> ctx { customerId, userId, role, canSeePicklistMoney, canSeePurchasePrice, deviceId }
  -> ACTIONS dispatch table -> modules/<domain> handler -> PostgREST/RPC
```

Module ownership: `modules/auth` (session actions), `modules/catalog`
(products), `modules/inventory` (store eligibility and narrow POS lookup),
`modules/sales` (sales + voids), `modules/register` (shifts +
cash), `modules/users` (staff admin), `modules/finance` (money tracking),
`modules/warehouse` (picklists + customers), `modules/reporting`
(dashboard/reports/audit). Shared machinery (JWT, PBKDF2, license gate,
login throttle, phone normalization, demo-user seeding, CORS/JSON helpers,
pagination, RPC error mapping, hydration helpers) lives in `shared/`.

`Deno.serve` is guarded by `import.meta.main`; tests import `handleRequest`
and inject a mock DB. No monolithic implementation is retained — the old
inline handler was removed when the router went live.

### Test coverage

`pos-api/tests/` — Deno tests against an in-memory PostgREST mock
(`mock_db.ts`), no credentials or network required:

- `router_test.ts` — transport guards, auth/JWT/session revocation,
  OWNER_ONLY + feature gates, tenant isolation, response shapes,
  pagination, audit writes, full action-registration parity.
- `picklist_test.ts` — `deletePicklistItem` parent status/`updated_at`
  regression, last-line header tombstone, COMPLETED freeze, 404s.
- `architecture_test.ts` — guards against the entry point regressing to an
  inline monolithic handler.
- `pos_inventory_test.ts` — POS-only lookup authorization, tenant/store
  isolation, purchase-price omission, catalogue-mutation denial, applied/conflicted
  sale responses, and owner-only conflict resolution.

Run: `deno test --allow-env --allow-read backend/supabase/functions/pos-api/tests/`

---

## Unauthenticated Actions

### auth

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `has_users` | `(db, body) → Response` | Check if any users exist for activation code. Returns `{ ok, has_users }`. |
| `login` | `(db, body) → Response` | Authenticate user by phone/username + password. Returns JWT token, role, permissions. Includes demo password rotation for first OWNER login. |
| `setup_owner` | `(db, body) → Response` | Bootstrap owner account from activation code. Validates phone number, creates owner user via RPC `pos_setup_owner`. Sets up demo cashier account. |
| `issue_actor_grant` | `(db, body) → Response` | Re-verify the user's password and signed device license, then mint a short-lived device-bound grant for sync. Public transport, but never a bypass of credential or license checks. |
| `owner_void_session` | `(db, body) → Response` | An owner's actor grant and the signed license of the same device give a ten-minute session limited to void actions. Public transport, but never a bypass of either check. |

**Behavior notes:**

- Password hashing: PBKDF2-HMAC-SHA256, 210k iterations, per-user random 16-byte salt
- Session TTL: ~10 years (`SESSION_TTL_SECONDS`) — revocation done via `token_version` bump
- Login throttle: 10 attempts per minute per `(customerId, username)` pair; locks out for 5 minutes
- Demo user seeding: auto-rotates demo password on each OWNER setup, marks version in `pos_settings.demo_pw_version`

---

## Authenticated Actions

All authenticated actions require a valid JWT in `Authorization: Bearer <token>` header (or legacy `body.token`). The JWT payload is `{ sub, cid, role, tv, exp }`. A middleware layer then:

1. Verifies JWT signature and expiry
2. Loads active user record via `pos_users` (checks `active = true`, `deleted_at IS NULL`)
3. Checks token version (`tv`) matches to detect credential changes
4. Enforces feature-gate permissions for non-owner roles
5. Passes a `Ctx` object into every handler

### catalog — Products

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `list_products` | `(db, ctx, body) → Response` | List products with optional category filter, search, pagination. Requires `pos`. POS-only responses project out `bought_price_minor_units`; owners/inventory users retain the full row. |
| `save_product` | `(db, ctx, body) → Response` | Upsert product (insert or update). Requires `inventory`. Handles image upload, serial number tracking. Audit: `PRODUCT_SAVED`. |
| `update_product` | `(db, ctx, body) → Response` | Update existing product fields without full replace. Requires `inventory`. Audit: `PRODUCT_UPDATED`. |
| `deactivate_product` / `reactivate_product` | `(db, ctx, body) → Response` | Set product active state. Both require `inventory`. |
| `save_product_image` | `(db, ctx, body) → Response` | Save/replace a product image (v34: composite PK customer_id,product_id,image_id; up to 5 images; hero mirrors image_id onto products.image_id). Requires `inventory`. Audit: `PRODUCT_IMAGE_SAVED`. |
| `delete_product_image` | `(db, ctx, body) → Response` | Delete a product image by image_id. Requires `inventory`. Audit: `PRODUCT_IMAGE_DELETED`. |
| `list_product_categories` | `(db, ctx) → Response` | List product categories (active and archived). Requires `inventory`. |
| `save_product_category` | `(db, ctx, body) → Response` | Upsert product category. Requires `inventory`. Audit: `PRODUCT_CATEGORY_SAVED`. |
| `archive_product_category` | `(db, ctx, body) → Response` | Archive/unarchive a category (soft delete). Requires `inventory`. Audit: `PRODUCT_CATEGORY_ARCHIVED`. |
| `delete_product_category` | `(db, ctx, body) → Response` | Hard delete category (only if no products reference it). Requires `inventory`. Audit: `PRODUCT_CATEGORY_DELETED`. |

### inventory — POS lookup, store eligibility, products, categories, images

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `list_sellable_stores` | `(db, ctx) → Response` | List live tenant stores explicitly marked `pos_direct_deduction`. Requires `pos`; returns only id and name. |
| `search_pos_products` | `(db, ctx, body) → Response` | Search active products (by name or code) associated with one eligible store and return that store's on-hand milliunits. Requires `pos`; purchase price is not selected or returned. |
| `set_store_pos_deduction` | `(db, ctx, body) → Response` | Explicitly enable or disable ordinary direct deduction for a live store. Requires `inventory`; audit: `STORE_POS_DEDUCTION_UPDATED`. |

| `list_inventory_conflicts` | `(db, ctx, body) → Response` | Owner-only list of persisted stock conflicts and their durable movement ids. |
| `resolve_inventory_conflict` | `(db, ctx, body) → Response` | Owner-only audited reconciliation decision. Records the decision without fabricating stock or converting a rejected movement to applied. |
| `stock_adjust`, `stock_transfer`, `stocktake_start`, `stocktake_cancel` | `(db, ctx, body) → Response` | Web stock operations (2026-12-13): build the native aggregate and post it via `pos_apply_stock_operation`. Requires `inventory`. Audit: `STOCK_ADJUSTMENT` / `STOCK_TRANSFER` / `STOCKTAKE_CANCELLED`. |
| `stocktake_confirm` | `(db, ctx, body) → Response` | `pos_confirm_stocktake` (20270111): stale-count guard under row locks, then STOCKTAKE movements. Requires `inventory`. Audit: `STOCKTAKE_CONFIRMED`. |
| `list_stock_movements`, `list_stock_operations`, `list_low_stock` | `(db, ctx, body) → Response` | Tenant-scoped ledger reads matching the native repository. Requires `inventory`. |

| `save_product_image` | `(db, ctx, body) → Response` | Save/replace a product image (v34: composite PK customer_id,product_id,image_id; up to 5 images; hero mirrors image_id onto products.image_id). Requires `inventory`. Audit: `PRODUCT_IMAGE_SAVED`. |
| `delete_product_image` | `(db, ctx, body) → Response` | Delete a product image by image_id. Requires `inventory`. Audit: `PRODUCT_IMAGE_DELETED`. |
| `list_product_categories` | `(db, ctx) → Response` | List product categories (active and archived). Requires `inventory`. |
| `save_product_category` | `(db, ctx, body) → Response` | Upsert product category. Requires `inventory`. Audit: `PRODUCT_CATEGORY_SAVED`. |
| `archive_product_category` | `(db, ctx, body) → Response` | Archive/unarchive a category (soft delete). Requires `inventory`. Audit: `PRODUCT_CATEGORY_ARCHIVED`. |
| `delete_product_category` | `(db, ctx, body) → Response` | Hard delete category (only if no products reference it). Requires `inventory`. Audit: `PRODUCT_CATEGORY_DELETED`. |

Historical and newly created stores default to ineligible. This explicit boolean
is the classification boundary for the future warehouse-connected store; no
name, identifier, balance, or other heuristic is treated as store type.

### procurement — Suppliers, purchase orders, receipts, direct purchases

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `list_suppliers`, `get_supplier`, `list_purchase_orders`, `get_purchase_order`, `list_purchase_receipts`, `list_direct_purchases`, `get_direct_purchase`, `last_purchase_cost` | `(db, ctx, body) → Response` | Tenant-scoped reads matching the native repositories. Requires `inventory` or `purchased`. |
| `save_supplier`, `set_supplier_archived` | `(db, ctx, body) → Response` | `pos_web_save_supplier` / `pos_web_set_supplier_archived` (20270112). Requires `inventory`. Audit: `SUPPLIER_CREATED` / `SUPPLIER_UPDATED` / `SUPPLIER_ARCHIVED` / `SUPPLIER_UNARCHIVED`. |
| `save_purchase_order`, `submit_purchase_order`, `cancel_purchase_order` | `(db, ctx, body) → Response` | `pos_web_save_purchase_order` / `pos_web_transition_purchase_order` (20270112). Requires `inventory`. Audit: `PO_CREATED` / `PO_UPDATED` / `PO_SUBMITTED` / `PO_CANCELLED`. |
| `post_purchase_receipt`, `create_direct_purchase` | `(db, ctx, body) → Response` | Build the native aggregate and post it via `pos_apply_purchase_receipt` / `pos_apply_direct_purchase` (the sync apply functions). Requires `inventory`. |
| `purchase_void_check`, `request_purchase_void` | `(db, ctx, body) → Response` | Requires `inventory`: preview a purchase void (`pos_purchase_void_check`) and ask the owner for it. |
| `void_purchase`, `approve_purchase_void`, `reject_purchase_void` | `(db, ctx, body) → Response` | OWNER_ONLY: `pos_purchase_void_core` / `pos_purchase_void_decide` take the stock back and mark the purchase VOIDED in one transaction. |

### sales — Point of Sale

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `next_receipt_number` | `(db, ctx) → Response` | Get next receipt number from counter. Atomic increment via row-level lock. |
| `insert_sale` | `(db, ctx, body) → Response` | Create sale with line items. Handles discount, tax, payment method splitting. Inventory lines atomically deduct their selected eligible store through `pos_create_sale` + `pos_apply_stock_movement`; manual lines do not touch stock. Audit: `SALE_INSERTED`. |
| `get_sale` | `(db, ctx, body) → Response` | WEB-01: after a timed-out `insert_sale`, reports whether the sale id exists for this tenant. Returns only `found`, `id`, `receipt_number`, `status`. Read-only, no audit. |
| `search_sales` | `(db, ctx, body) → Response` | Search sales by date range, receipt number, customer, payment method. Paginated. Excludes demo user sales when flag set. |
| `voidSale` | `(db, ctx, body) → Response` | Void entire sale (owner-only). Restocks items. Audit: `SALE_VOIDED`. |
| `requestVoid` | `(db, ctx, body) → Response` | Request void from cashier (non-owner). Creates void request record for owner approval. |
| `listVoidRequests` | `(db, ctx, body) → Response` | List pending void requests. Owner only feature-gated but callable by any authenticated user with feature access. |
| `decideVoid` | `(db, ctx, body, decision) → Response` | Approve/reject a void request. Owner-only (`OWNER_ONLY` gate). Updates request status and, when approved, restores each inventory line exactly once from its original deduction. |

Inventory sale responses include `inventory_status` (`MANUAL`, `APPLIED`,
`CONFLICT`, or `UNRECONCILED`). A preserved sale whose deduction was rejected or
is incomplete returns HTTP 409 with the sale id and durable `conflict_ids`; it
must not be presented as successfully synchronized.

### register — Shift Management

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `getActiveShift` | `(db, ctx) → Response` | Fetch currently open shift (if any). |
| `ensureShift` | `(db, ctx) → Response` | Ensure an open shift exists (create if none). Via RPC `pos_ensure_shift`. |
| `registerSnapshot` | `(db, ctx, body) → Response` | Cash snapshot for open shift. Computes expected cash via RPC `pos_expected_cash`, fetches counters via `pos_shift_counters`. Supports period filtering. |
| `shiftHistory` | `(db, ctx, body) → Response` | List shifts with optional status/date filters. Paginated. Excludes demo cashier shifts. |
| `openShift` | `(db, ctx, body) → Response` | Open new shift with opening cash amount. Via RPC `pos_open_shift`. |
| `closeShift` | `(db, ctx, body) → Response` | Close shift with closing cash amount. Validates amounts, computes difference. Via RPC `pos_close_shift`. Returns `expected_cash_minor_units`. |
| `shiftSummary` | `(db, ctx, body) → Response` | Detailed shift summary. Owner-only can review closed shifts. Via RPC `pos_shift_summary`. Returns cash/bank/void/deposit/withdrawal totals. |
| `addCashMovement` | `(db, ctx, body) → Response` | Record deposit, withdrawal, or expense against current shift. Requires open shift. Photo upload supported (max 300KB). Via RPC `pos_add_cash_movement`. |
| `listCashMovements` | `(db, ctx, body) → Response` | List cash movements with optional shift filter. Enriches with user names. Excludes demo user movements. Paginated. |

### finance — Personal Accounts & Entries

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `financeCategories` | `(db, ctx) → Response` | List all categories (including deleted). Returns array of `{ id, name, deleted_at? }`. |
| `financeDeletedCategories` | `(db, ctx) → Response` | List only deleted categories (recycle bin view). |
| `financeSummaries` | `(db, ctx) → Response` | Summarize entries by category with totals. Uses RPC `pos_finance_summary`. |
| `financeCreateCategory` | `(db, ctx, body) → Response` | Create new finance category/person. Audit: `FINANCE_CATEGORY_CREATED`. |
| `financeRenameCategory` | `(db, ctx, body) → Response` | Rename existing category. Audit: `FINANCE_CATEGORY_RENAMED`. |
| `financeDeleteCategory` | `(db, ctx, body) → Response` | Soft-delete category (move to recycle bin). Audit: `FINANCE_CATEGORY_DELETED`. |
| `financeRestoreCategory` | `(db, ctx, body) → Response` | Restore soft-deleted category. Audit: `FINANCE_CATEGORY_RESTORED`. |
| `financePermanentlyDeleteCategory` | `(db, ctx, body) → Response` | Hard delete category and all associated entries. Via RPC `pos_delete_finance_category`. |
| `financeAddEntry` | `(db, ctx, body) → Response` | Create new finance entry (income/expense). Validates category exists. Status defaults to PENDING. Audit: `FINANCE_ENTRY_ADDED`. |
| `financeUpdateEntry` | `(db, ctx, body) → Response` | Update pending entry details. Rejects updates to completed entries. Audit: `FINANCE_ENTRY_UPDATED`. |
| `financeMarkCompleted` | `(db, ctx, body) → Response` | Complete a pending entry. Via RPC `pos_complete_finance`. |
| `financeDeleteEntry` | `(db, ctx, body) → Response` | Delete entry. Via RPC `pos_delete_finance_entry`. |
| `financeSearchEntries` | `(db, ctx, body) → Response` | Search entries by date range, category, keyword, amount range. Paginated. |
| `financePersonTotals` | `(db, ctx, body) → Response` | Get totals per person/category over date range. Aggregates from entries table. |

### warehouse — Picklists & Customers

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `listPicklists` | `(db, ctx, body) → Response` | List picklists with optional status/customer/name filters. Shows item counts and progress. Excludes customer-only picklists unless requester has `warehouse_fill` permission. |
| `getPicklistItems` | `(db, ctx, body) → Response` | Fetch picklist with items, pricing (if permitted), and customer info. Shows remaining qty if partially filled. |
| `createPicklist` | `(db, ctx, body) → Response` | Create new picklist with initial items. Auto-fills supplier prices if permitted. Audit: `PICKLIST_CREATED`. |
| `updatePicklistItems` | `(db, ctx, body) → Response` | Batch update multiple line items at once. Replaces all items atomically. Recalculates totals and status. Audit: `PICKLIST_UPDATED`. |
| `updatePicklistItem` | `(db, ctx, body) → Response` | Update single line item field (qty, price, note). Recalculates line total and list status. Audit: `PICKLIST_ITEM_UPDATED`. |
| `deletePicklistItem` | `(db, ctx, body) → Response` | Soft-delete line item. Removes from pending/partial states automatically. If last item deleted, also closes parent picklist. Audit: `PICKLIST_UPDATED`. |
| `deletePicklist` | `(db, ctx, body) → Response` | Soft-delete entire picklist (header + all active lines). Audit: `PICKLIST_DELETED`. |
| `getCustomers` | `(db, ctx, body) → Response` | List suppliers/customers with optional search. Required for picklist creation. |
| `addCustomer` | `(db, ctx, body) → Response` | Create new supplier/customer record. Deduplicates by normalized name. Audit: `CUSTOMER_ADDED`. |
| `togglePicklistItem` | `(db, ctx, body) → Response` | Toggle item taken/completed status. Updates `taken_qty` and recalculates picklist status. Audit: `PICKLIST_UPDATED`. |

### pickups — Collect later (F1)

Thin wrappers over the `SECURITY DEFINER` RPCs in migration
`20270116000000_collect_later.sql`; all money/quantity math runs inside
Postgres in one transaction.

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `listWaitingPickups` | `(db, ctx, body) → Response` | `pickups` gate. Waiting collect-later sales with per-line Ordered/Collected/Cancelled/Waiting (smallest-unit milliunits) via `pos_list_waiting_pickups`. |
| `recordPickup` | `(db, ctx, body) → Response` | `pickups` gate. Appends PICKUP rows via `pos_record_pickup`; no stock movement. |
| `pickupHistory` | `(db, ctx, body) → Response` | `pickups` gate. Append-only history for one sale; resolves actor display names. |
| `cancelPickupRemainder` | `(db, ctx, body) → Response` | Requires `pickups`. `pos_cancel_pickup_remainder` returns `{refund_minor}`; stock returns via a `PICKUP_CANCEL` operation. |
| `swapCollectLater` | `(db, ctx, body) → Response` | OWNER_ONLY (+ `pickups` inside the RPC). `pos_swap_collect_later` cancels the waiting remainder (CASH, note `SWAP:<new receipt>`) and books the replacement collect-later sale atomically; returns `{refund_minor, new_sale_id, new_receipt_number}`. |

### bulk_orders — Bulk orders (F2)

Thin wrappers over the `SECURITY DEFINER` RPCs in migration
`20270118000000_bulk_orders.sql`; the tenant comes from the verified caller
and EXECUTE is revoked from PUBLIC/anon/authenticated.

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `list_bulk_orders` | `(db, ctx, body) → Response` | Feature-gated (`bulk_orders` or `bulk_orders_take`): paginated orders with items/workers paid and balance. |
| `get_bulk_order` | `(db, ctx, body) → Response` | Feature-gated (`bulk_orders` or `bulk_orders_take`): one order with lines, takes, payments and `pos_bulk_order_json` totals. |
| `save_bulk_order` | `(db, ctx, body) → Response` | Requires `bulk_orders`: create or edit an order and its lines; lines get `unit_cost_mm` when checked. |
| `release_bulk_order` | `(db, ctx, body) → Response` | Requires `bulk_orders`: release the faktur. |
| `unrelease_bulk_order` | `(db, ctx, body) → Response` | OWNER_ONLY: stop takes and block payments. |
| `take_bulk_order_line` | `(db, ctx, body) → Response` | Requires `bulk_orders_take`: append a TAKE row and post the `BULK_ORDER_TAKE` stock operation. |
| `untake_bulk_order_line` | `(db, ctx, body) → Response` | OWNER_ONLY: append a RETURN row and post the cost-bearing `BULK_ORDER_RETURN` stock operation. |
| `faktur_pay` | `(db, ctx, body) → Response` | OWNER_ONLY: pay one faktur; CASH needs an open shift. |
| `archive_bulk_order` | `(db, ctx, body) → Response` | Requires `bulk_orders`: archive a finished, paid faktur. |
| `set_bulk_order_rest_moved` | `(db, ctx, body) → Response` | OWNER_ONLY: mark or undo rest moved. |
| `cancel_bulk_order_lines` | `(db, ctx, body) → Response` | Cancel untaken lines and refund in one transaction. Permissions depend on whether goods were sent to ቀሪ እቃ. |
| `bulk_orders_report` | `(db, ctx, body) → Response` | Requires `reports`: bulk-order revenue lines for a date range. |

### settings — Shop profile (F3 printing)

Thin wrappers over `pos_get_shop_profile` / `pos_save_shop_profile` in
migration `20270119000000_shop_profile.sql`; `get_shop_profile` is readable
by any signed-in user (empty feature list), `save_shop_profile` is OWNER_ONLY.

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `get_shop_profile` | `(db, ctx, body) → Response` | Read the tenant's optional printed shop header (single `shop_profile` row). |
| `save_shop_profile` | `(db, ctx, body) → Response` | OWNER_ONLY: save the shop header (name, phone, address, TIN, footer note, logo PNG). |

### reporting — Dashboards & Audit

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `dashboardSummary` | `(db, ctx, body) → Response` | Dashboard KPIs: today's sales, recent sales count, low-stock products, pending picklists. Requires owner or specific feature flags. |
| `revenueTrend` | `(db, ctx, body) → Response` | Daily revenue trend over configurable period (default 30 days). Groups by `DATE(created_at)`. |
| `reportSummary` | `(db, ctx, body) → Response` | Detailed sales report: daily breakdown, payment method split, top products. Period defaults to previous calendar month. |
| `listAudit` | `(db, ctx, body) → Response` | List audit log entries. Filters by entity type/user/action/date. Ordered by created_at desc. Admin audience. |

### users — Staff Management (Owner-only for mutations)

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `listUsers` | `(db, ctx, body) → Response` | List all staff users with roles, active status, join dates. Supports search by name/phone. Excludes demo user from results. |
| `createUser` | `(db, ctx, body) → Response` | Create new staff account. OWNER_ONLY action. Requires owner session verification via RPC. Password min 12 chars for owner, 8 for others. |
| `setUserPermissions` | `(db, ctx, body) → Response` | Update user feature permissions. OWNER_ONLY. Sanitizes input to only known FEATURE_KEYS. Audit: `USER_PERMISSIONS_CHANGED`. |
| `setUserPhone` | `(db, ctx, body) → Response` | Update user phone number. OWNER_ONLY. Validates phone format. Audit: `USER_PHONE_CHANGED`. |
| `resetPassword` | `(db, ctx, body) → Response` | Force password reset by owner. Generates random 14-char password. OWNER_ONLY. Audit: `PASSWORD_RESET`. |
| `setUserActive` | `(db, ctx, body) → Response` | Activate/deactivate user account. OWNER_ONLY. Logs reason in audit. Audit: `USER_ACTIVATED` / `USER_DEACTIVATED`. |
| `deleteUser` | `(db, ctx, body) → Response` | Marks the account deleted (`deleted_at`) and keeps the row, so every device learns of it. OWNER_ONLY. Audit: `USER_DELETED`. |

### licensing — Device administration (owner-only)

| Action | Signature | Description |
| -------- | ----------- | ------------- |
| `list_devices` | `(db, ctx, body) → Response` | List tenant device seats and license status. |
| `deactivate_device` | `(db, ctx, body) → Response` | Revoke a device seat. Requires an owner session. |
| `reactivate_device` | `(db, ctx, body) → Response` | Reactivate a deactivated device via `pos_reactivate_device`. Owner session. |

---

## Authorization Model

### Feature Gates (`ACTION_FEATURES`)

| Action(s) | Required Permission(s) |
| ----------- | ---------------------- |
| `dashboard_summary`, `revenue_trend` | `dashboard` |
| `list_products`, `next_receipt_number`, `insert_sale`, `get_sale`, `request_void`, `list_sellable_stores`, `search_pos_products` | `pos` |
| `save_product`, `update_product`, `deactivate_product`, `reactivate_product`, `set_store_pos_deduction`, and inventory management actions | `inventory` |
| `get_shift`, `ensure_shift`, `register_snapshot`, `open_shift`, `close_shift`, `add_cash_movement`, `shift_summary` | `register` |
| `finance_*` | `finance` |
| `list_picklists`, `get_picklist_items`, `get_customers` (reads) | also `bulk_orders_take` |
| `list_picklists`, `get_picklist_items`, `create_picklist`, `update_picklist_items`, `update_picklist_item`, `toggle_picklist_item` | `warehouse`, `warehouse_fill` |
| `delete_picklist_item`, `delete_picklist`, `get_customers`, `add_customer` | `warehouse`, `warehouse_fill` |
| `list_waiting_pickups`, `record_pickup`, `pickup_history` | `pickups` |
| `cancel_pickup_remainder`, `swap_collect_later` | OWNER_ONLY |
| `search_sales` | `history`, `register_history` |
| `request_void` | `pos`, `history`, `register_history` |
| `report_summary` | `reports` |
| `report_profit_summary`, `report_profit_by_day`, `report_item_profit`, `report_inventory_value`, `report_stock_losses` | `reports` **and** `cost_profit` (the `COST_REPORTS` policy — every other gate unlocks on ANY listed tick) |
| `list_bulk_orders`, `get_bulk_order` | `bulk_orders`, `bulk_orders_take` |
| `save_bulk_order` | `bulk_orders` |
| `take_bulk_order_line` | `bulk_orders_take` |
| `bulk_orders_report` | `reports` |
| `get_shop_profile` | none (empty list: any signed-in user) |
| Procurement reads (`list_suppliers`, `get_supplier`, `list_purchase_orders`, `get_purchase_order`, `list_purchase_receipts`, `list_direct_purchases`, `get_direct_purchase`, `last_purchase_cost`) | `inventory`, `purchased` |
| Procurement writes (`save_supplier`, `set_supplier_archived`, `save_purchase_order`, `submit_purchase_order`, `cancel_purchase_order`, `post_purchase_receipt`, `create_direct_purchase`, `request_purchase_void`) | `inventory` |
| `list_users` | `users` |
| `list_audit` | `audit` |
| `shift_history`, `list_cash_movements` | `register_history` |

A page's tick also opens the lists that page reads; the full table is in
[feature-ownership.md](feature-ownership.md) ("Reads that come with a page").

### Owner-Only Actions (`OWNER_ONLY`)

These actions reject any non-owner role with HTTP 403 regardless of feature permissions:

- `void_sale`, `approve_void`, `reject_void`, `list_void_requests`
- `void_purchase`, `approve_purchase_void`, `reject_purchase_void`, `send_again`
- `list_inventory_conflicts`, `resolve_inventory_conflict`, `set_store_pos_deduction`, `set_store_auto_picklist`
- `reset_password`, `set_user_active`, `create_user`, `set_user_permissions`, `set_user_phone`, `delete_user`
- `delete_credit_customer`
- `list_devices`, `deactivate_device`, `reactivate_device`
- `swap_collect_later`
- `unrelease_bulk_order`, `untake_bulk_order_line`, `set_bulk_order_rest_moved`, `faktur_pay`
- `save_bulk_customer`, `remove_bulk_customer`, `move_bulk_customer`, `save_faktur_city`, `delete_faktur_city`
- `approve_cash_void`, `reject_cash_void`
- `save_shop_profile`

---

## Error Response Contract

Every action returns one of:

```typescript
{ ok: true, ...data }      // Success
{ ok: false, error: string }  // Business error (4xx)
```

Unhandled exceptions return:

```typescript
{ ok: false, error: "Internal error." }  // 500
```

Known error patterns:

- `"Not signed in."` — 401 (invalid/expired JWT)
- `"Session no longer valid."` — 403 (user deactivated or token version mismatch)
- `"Owner access required."` — 403 (non-owner hitting OWNER_ONLY action)
- `"Not permitted for this account."` — 403 (cashier missing feature permission)
- `"POST required"` — 405 (wrong HTTP method)
- `"Unknown action: <action>"` — 400 (unrecognized action name)
- Preserved sale + `inventory_status: CONFLICT|UNRECONCILED` — 409 with sale `id` and `conflict_ids`; the sale exists, but inventory synchronization is not successful

---

## Security Notes

### Password Storage

- PBKDF2-HMAC-SHA256, 210,000 iterations
- 16-byte random salt per user
- Stored as `<iterations>$<base64_hash>` in `pw_hash` column
- Timing-safe comparison for verification
- Homoglyph attack mitigation: usernames normalized via `_escape_sql_like()`

### Session Security

- Stateless JWT: `{ sub: userId, cid: customerId, role, tv: tokenVersion, iat, exp }`
- HMAC-SHA256 signature with `POS_API_JWT_SECRET` env var
- No server-side session store
- Token revocation via `token_version` column bump on password change/account deactivation
- 10-year expiry but revoked at next use if `tv` mismatch detected

### Tenant Isolation

- All queries include `.eq('customer_id', ctx.customerId)` or equivalent
- `customer_id` extracted from JWT, never from request body
- Service role key used for database access (bypasses RLS)
- POS-only catalogue projections omit purchase price; inventory mutations require the separate `inventory` feature
- No cross-tenant data leakage possible from application logic

### Audit Trail

All write operations emit audit records to `audit_log` table via `audit(db, customerId, userId, eventCode, message)` helper. Covers:

- Account lifecycle (CREATE, DEACTIVATE, REACTIVATE, DELETE)
- Credential changes (PASSWORD_CHANGED, PASSWORD_RESET)
- Financial transactions (SALE_INSERTED, SALE_VOIDED, FINANCE_ENTRY_ADDED, etc.)
- Catalog changes (PRODUCT_SAVED, PRODUCT_UPDATED, PICKLIST_*)
- User management (USER_*, CUSTOMER_*)

---

## Migration Impact Assessment

### Compatibility Posture

- Existing public action names and JWT claims remain compatible
- Historical/manual sale rows without a store reference remain inventory-free
- New direct inventory sales require an explicit original store
- PostgreSQL public RPC signatures are preserved through wrappers
- Preserved-but-conflicted inventory sales add an explicit HTTP 409 outcome

### Behavioral Equivalents

- Login flow: same throttling, same demo user seeding, same password requirements
- Sale insertion: same stock deduction, same receipt generation, same void workflow
- Shift management: same RPC calls, same expected cash calculation
- Finance: same soft-delete pattern, same category renaming behavior

### Files Added (no deletions from original repo)

- 28 new files under `supabase/functions/pos-api/`
- Original `index.ts` rewritten (not deleted) to act as router
- No git history loss — all original code preserved in new locations

## Round 3 additions (schema v50)

| Action | Feature gate | Owner only | SQL core |
| --- | --- | --- | --- |
| `edit_sale` | `pos` | no | `pos_sale_edit_apply_core` |
| `request_cash_void` | `register` | no | `pos_cash_movement_void_request` |
| `approve_cash_void` | `register` | yes | `pos_cash_movement_void_approve` |
| `reject_cash_void` | `register` | yes | `pos_cash_movement_void_reject` |

The legacy paid-step and bulk payment actions were removed in Round 6. Payments use `faktur_pay` for one faktur.

## Salesman additions (schema v54)

All run in `modules/salesman/salesman_actions.ts`; tenant and actor come from
the verified session.

| Action | Feature gate | Owner only | SQL |
| --- | --- | --- | --- |
| `salesman_book` | `salesman` | no (costs only for an owner) | `pos_salesman_book` |
| `create_salesman_sale` | `salesman` | no | `pos_salesman_write` |
| `salesman_to_give` | `warehouse`, `warehouse_fill`, `bulk_orders_take` | no | `pos_salesman_to_give` |
| `give_salesman_sale` | `warehouse`, `warehouse_fill`, `bulk_orders_take` | no | `pos_salesman_write` |
| `save_salesman_item`, `adjust_salesman_item`, `edit_salesman_sale`, `release_salesman_sale`, `pay_salesman_sale`, `cancel_salesman_sale`, `archive_salesman_sale` | - | yes | `pos_salesman_write` |
