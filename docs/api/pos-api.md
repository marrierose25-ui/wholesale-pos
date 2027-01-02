# pos-api actions

All actions POST to `/functions/v1/pos-api` with `{"action":"<name>","payload":{...}}`. Six actions (`login`, `setup_owner`, `has_users`, `issue_actor_grant`, `owner_void_session`, `password_session`) accept unauthenticated transport; `issue_actor_grant` still requires password and signed-license verification.

## Auth Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `login` | POST | ❌ | Issue JWT |
| `setup_owner` | POST | ❌ | Bootstrap first user |
| `has_users` | POST | ❌ | Tenant probe |
| `issue_actor_grant` | POST | ❌ | Password + license verified device grant for sync |
| `owner_void_session` | POST | ❌ | Owner's grant + license: a session that can only void and decide voids |
| `password_session` | POST | ❌ | A person's grant + license: a session that can only change passwords |
| `change_password` | POST | AUTH | Rotate own secret |

## Catalog Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `list_products` | POST | POS / PURCHASED / BULK_ORDERS | The whole catalogue; rows for those without `purchased` omit purchase price; `avg_cost_mm` is stripped unless the actor is OWNER or holds `cost_profit` |
| `save_product` | POST | INVENTORY | Upsert product |
| `update_product` | POST | INVENTORY | Partial update; sent `pack_units_json` goes through `pos_update_product_unit_chain`, which keeps the biggest-unit count of stocked products via ledger adjustments (409 while an open stocktake lists the product) |
| `deactivate_product` | POST | INVENTORY | Deactivate product |
| `reactivate_product` | POST | INVENTORY | Reactivate product |

## Inventory Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `list_sellable_stores` | POST | POS / HISTORY | Live stores explicitly enabled for direct POS deduction |
| `search_pos_products` | POST | POS / HISTORY | Active products (by name or code) and on-hand stock for one eligible store; excludes purchase prices |
| `list_stores` | POST | INVENTORY | Manageable tenant stores |
| `create_store` | POST | INVENTORY | Create a store |
| `set_store_pos_deduction` | POST | INVENTORY | Explicitly classify a store for ordinary direct POS deduction |
| `delete_store` | POST | INVENTORY | Delete an empty store |
| `list_inventory` | POST | INVENTORY / PURCHASED | Per-store inventory balances; `avg_cost_mm` stripped without `cost_profit` |
| `create_inventory_product` | POST | INVENTORY | Create a product with initial store stock |
| `save_product_image` | POST | INVENTORY | Save a product image (up to 5; the main one is also named in `products.image_id`) |
| `list_inventory_conflicts` | POST | OWNER_ONLY | List persisted inventory conflicts |
| `resolve_inventory_conflict` | POST | OWNER_ONLY | Record an audited reconciliation decision |
| `stock_adjust` | POST | INVENTORY | Post a signed adjustment (`ADJUSTMENT_IN/OUT`) for one store and product; returns the operation aggregate |
| `stock_transfer` | POST | INVENTORY | Move stock between two live stores (`TRANSFER_OUT` + `TRANSFER_IN`, destination row created when needed) |
| `stocktake_start` | POST | INVENTORY | Open a DRAFT stocktake; each line snapshots the live on-hand |
| `stocktake_confirm` | POST | INVENTORY | Post a DRAFT stocktake through `pos_confirm_stocktake` (refused with 409 when stock moved after the count; a retry of a posted one is a no-op) |
| `stocktake_cancel` | POST | INVENTORY | Cancel a DRAFT stocktake |
| `list_stock_movements` | POST | INVENTORY | Movement ledger, newest first, with sale context; filters store/product/kind/from/to, `offset` + `limit` (max 500); `unit_cost_mm` stripped without `cost_profit`; each row also carries `created_by_name`, and a faktur's row its `partner_name`, `unit_price_minor_units` and `line_total_minor_units` |
| `list_stock_operations` | POST | INVENTORY | Stock operations with their lines and movements (max 200); movement `unit_cost_mm` stripped without `cost_profit` |
| `list_low_stock` | POST | INVENTORY | Products at or below their reorder threshold, per live store |

The write actions build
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
| `create_direct_purchase` | POST | `purchase_add` | Buy-and-stock with no supplier or order through `pos_apply_direct_purchase`; a retry with the same `purchase_id` returns the stored purchase |
| `list_direct_purchases` | POST | INVENTORY or PURCHASED | Direct purchases with lines, newest first; `void_pending: true` returns only those waiting for the owner |
| `get_direct_purchase` | POST | INVENTORY or PURCHASED | One direct purchase (`purchase: null` when missing) |
| `purchase_void_check` | POST | INVENTORY | What voiding `purchase_id` would do: stock left per store and product, sales since then, and what is short |
| `request_purchase_void` | POST | INVENTORY | Ask the owner to void (`purchase_id`, `request_id`, `reason`); a retry with the same `request_id` changes nothing |
| `void_purchase` | POST | OWNER_ONLY | Void now (`purchase_id`, `reason`, `expected_edit_count`); refused when a store has less left than the purchase brought |
| `approve_purchase_void`, `reject_purchase_void` | POST | OWNER_ONLY | Decide a waiting request |
| `send_again` | POST | OWNER_ONLY | `id` = sale, purchase or void request: the next pull brings it once more, for a till whose offline void was decided otherwise |
| `last_purchase_cost` | POST | INVENTORY or PURCHASED | `cost_mm` per smallest unit of the newest purchase line for `product_id` across direct purchases and receipts; with no purchase history it falls back to the product's bought price converted by the biggest-unit factor (`null` only when neither exists); powers purchase price pre-fill |

Suppliers and purchase orders are written by the `pos_web_*` functions, which hold the
rules and messages of the native repositories in one transaction. Receipts and
direct purchases build the aggregate a native till pushes and call the same
apply functions as sync, so stock moves through the one ledger writer.

## Sales Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `insert_sale` | POST | POS | Record a sale; inventory lines deduct atomically |
| `search_sales` | POST | HISTORY / REGISTER_HISTORY | Filtered history query, 1000 rows a page (`limit`, `offset`) |
| `next_receipt_number` | POST | POS | Atomic counter increment |
| `void_sale` | POST | OWNER_ONLY | Finalize void and restore original-store stock once. `refund` says how the money goes back (see below); without it the way it was paid, but a credit sale the customer partly repaid answers 409 `REFUND_REQUIRED` with `refund_minor_units` |
| `void_refund_amount` | POST | OWNER_ONLY | `{id}` of a sale or a void request: `refund_minor_units`, the money its void gives back |
| `request_void` | POST | POS / HISTORY / REGISTER_HISTORY | Cashier submits void request |
| `list_void_requests` | POST | OWNER_ONLY | Hydrated pending requests for owner |
| `approve_void` | POST | OWNER_ONLY | Approve request and restore stock; same `refund` as `void_sale` |
| `reject_void` | POST | OWNER_ONLY | Reject request without stock changes |

`refund` of `void_sale`, `approve_void` and `edit_sale` (kind `RETURN`) is
`{method, cash_minor_units, bank_name}`: CASH, BANK or BOTH, where
`cash_minor_units` is the cash part and the rest goes by bank; a return may also
be LOAN. The server works out the total. With `refund` the `payments` of the
return are worked out too, and what is sent is not used. A device that voided
without a connection adds `voided_at`.

`insert_sale` reports `inventory_status` as `MANUAL`, `APPLIED`, `CONFLICT`,
or `UNRECONCILED`. If the sale was preserved but its stock deduction was rejected
or remains incomplete, the response is HTTP 409 with the sale `id` and durable
`conflict_ids`; callers must not report inventory synchronization as successful.

After the sale commits, `insert_sale` writes the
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
| `list_credit_customers` | POST | POS | Customer directory (includes `customer_no`) |
| `save_credit_customer` | POST | POS | Create or rename a customer; returns `warning` when the phone matches another customer |
| `delete_credit_customer` | POST | OWNER_ONLY | Soft-delete a customer with no open faktur |

Loans remain on their sales. Customer numbers are assigned by the database trigger
(`pos_customers_assign_no`); duplicate phones do not block the save, they
return `warning` naming the existing customer number and name.

## Pickups Module (ቀሪ እቃ)

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `list_waiting_pickups` | POST | PICKUPS | Collect-later sales with per-line Ordered/Collected/Cancelled/Waiting/At-warehouse and `stock_unit` (the item's smallest unit; also on `list_done_pickups`) |
| `record_pickup` | POST | PICKUPS | Append PICKUP rows for collected quantities (free waiting, net of at-warehouse) |
| `send_pickup_to_warehouse` | POST | PICKUPS | Create a PENDING warehouse picklist for free waiting quantity at a chosen warehouse store |
| `pickup_history` | POST | PICKUPS | Append-only PICKUP/CANCEL history for one sale |
| `list_pickup_refunds` | POST | PICKUPS | Refund history grouped by refund, with payment parts and per-item totals |
| `list_faktur_refunds` | POST | PICKUPS | Refunds of a faktur's ቀሪ እቃ lines, grouped by refund, with payment parts and picked-up lines |
| `cancel_pickup_remainder` | POST | PICKUPS | Cancel waiting quantity: stock back, money back by `refund_method` CASH, BANK, BOTH (`refund_cash_minor` in cash, the rest by bank) or LOAN |
| `undo_pickup` | POST | OWNER_ONLY | Undo goods handed over from ቀሪ እቃ (`sale_item_id`, `quantity_milliunits`); goods given from a Warehouse list are undone there |
| `swap_collect_later` | POST | OWNER_ONLY | Cancel + replacement collect-later sale in one transaction |

All pickup actions are thin wrappers over `SECURITY DEFINER` functions
 (`pos_list_waiting_pickups`, `pos_record_pickup`,
`pos_cancel_pickup_remainder`, `pos_swap_collect_later`,
`pos_send_pickup_to_warehouse`, `pos_give_picklist_items`); the tenant comes from the verified caller
and EXECUTE is revoked from PUBLIC/anon/authenticated. Quantities are
smallest-unit milliunits. `cancel_pickup_remainder` returns
`{refund_minor}`; `swap_collect_later` returns
`{refund_minor, new_sale_id, new_receipt_number}` and takes
`initial_pickups` so the replacement's take-now PICKUP rows commit in the
same transaction. `send_pickup_to_warehouse` returns `{picklist_id}` and
only accepts a live store with `auto_picklist` and `pos_direct_deduction`.
Giving a collect-later picklist line through `update_picklist_items` calls
`pos_give_picklist_items`, which records the exact `PICKUP` and
posts the warehouse-to-counter `TRANSFER` when the stores differ. `undo_give_picklist_item` (owner only) does the same
backwards with an `UNDO_PICKUP` row. The OWNER
check runs inside the RPC as well as at the gateway.

## Bulk Orders Module (Faktur)

| Action | Method | Requires Auth | Summary |
| --- | --- | --- | --- |
| `list_bulk_orders`, `get_bulk_order` | POST | bulk_orders or bulk_orders_take | Orders, lines, takes, payments and derived totals |
| `save_bulk_order` | POST | bulk_orders | Create or edit; owner only after release. `based_on` is the `updated_at` the edit started from; refused when someone changed the faktur since |
| `release_bulk_order` | POST | bulk_orders | Release for taking |
| `unrelease_bulk_order`, `untake_bulk_order_line` | POST | OWNER_ONLY | Undo release or return goods |
| `take_bulk_order_line` | POST | bulk_orders_take | Record goods handed over |
| `bulk_order_leave_for_pickup` | POST | bulk_orders or bulk_orders_take | Send untaken goods to ቀሪ እቃ: all the chosen items, or none when one is refused |
| `archive_bulk_order` | POST | bulk_orders | Save a finished faktur to history, paid or not |
| `set_bulk_order_rest_moved` | POST | OWNER_ONLY | Mark or undo the rest moved to a new faktur |
| `faktur_pay` | POST | OWNER_ONLY | Note a cash or bank payment on one faktur that is not in history, up to its rest; the drawer does not move |
| `faktur_undo_payment` | POST | OWNER_ONLY | Take back one payment (`payment_id`) that was typed wrong, also in history; it counts as unpaid again, the drawer does not move, a second call changes nothing |
| `cancel_bulk_order_lines` | POST | bulk_orders or pickups for ቀሪ እቃ goods, otherwise OWNER_ONLY | Cancel untaken quantities and refund in the same transaction: the whole value of ቀሪ እቃ goods, at most the paid money for others, nothing with `refund_method` REST. BOTH takes `refund_cash_minor`. Cash comes out of the drawer |
| `set_bulk_customer_discount` | POST | OWNER_ONLY | Turn the discount prices of one customer on or off for new fakturs |
| `bulk_orders_report` | POST | reports | Faktur items, workers' price paid and unpaid balances |

Cash refunds need an open shift and leave its drawer; payments are only notes. Each payment belongs
to one faktur. The typed የፊት ቀሪ is included in the total and remaining balance,
and excluded from revenue, cost and profit. Paid parts are derived from the
payment amounts. Archived orders allow only handover and cancellation of their
ቀሪ እቃ goods. The gateway and SQL both enforce permissions.

## Settings Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `get_shop_profile` | POST | any signed-in user (empty feature list) | Read the optional printed shop header (name, phone, address, TIN, footer note, logo) and `banks` |
| `save_shop_profile` | POST | OWNER_ONLY | Save the shop header; non-owner sync pushes are rejected (`OWNER_AUTH_REQUIRED`) |

Backed by `pos_get_shop_profile` / `pos_save_shop_profile` and the
`shop_profile` branch of `pos_sync_apply_inventory_base`.

`banks` is the owner's bank list, one name on each line. Every body that moves
bank money takes an optional `bank_name` (60 letters at most, kept only on the
bank part): the `BANK` payments of `insert_sale`, `payments` of `edit_sale`
(without it the sale keeps the one it had), `faktur_pay`, `save_bulk_order`,
`cancel_bulk_order_lines`, `cancel_pickup_remainder` and `pay_salesman_sale`.
It is a copy of the name, so removing a bank changes no payment.

## Register Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `open_shift` | POST | REGISTER | Start a shift |
| `close_shift` | POST | REGISTER | End a shift with cash count |
| `get_shift` | POST | REGISTER or POS | Current shift status |
| `ensure_shift` | POST | REGISTER or POS | Auto-open if closed |
| `add_cash_movement` | POST | REGISTER | Record deposit/withdrawal |
| `list_cash_movements` | POST | REGISTER_HISTORY | Shift cash ledger, 1000 rows a page (`limit`, `offset`) |
| `register_snapshot` | POST | REGISTER | Mid-shift snapshot |
| `shift_summary` | POST | REGISTER | End-of-shift reconciliation |
| `shift_history` | POST | REGISTER_HISTORY | Cross-shift history, 1000 rows a page (`limit`, `offset`) |

## Warehouse Module

Warehouse lines include `qty_scale` with `requested_qty` and `taken_qty`.
The scale is 1 for whole units or 1000 for thousandths. Give requests send
`taken_qty` in the line's stored scale.

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `create_picklist` | POST | WAREHOUSE | New picklist with items |
| `update_picklist_items` | POST | WAREHOUSE | How much of each line is given; never more than it asks for, never back. `was` is what the screen showed: with it the difference is added to what others gave |
| `delete_picklist_item` | POST | WAREHOUSE / WAREHOUSE_FILL | Remove a line |
| `delete_picklist` | POST | WAREHOUSE / WAREHOUSE_FILL | Cancel entire picklist |
| `list_picklists` | POST | WAREHOUSE / WAREHOUSE_FILL / BULK_ORDERS_TAKE | Paginated, filterable |
| `get_picklist_items` | POST | WAREHOUSE / WAREHOUSE_FILL / BULK_ORDERS_TAKE | Detail + items |
| `get_customers` | POST | WAREHOUSE / WAREHOUSE_FILL / BULK_ORDERS_TAKE | Supplier/customer directory |
| `add_customer` | POST | WAREHOUSE | Add contact |

What a list asks for belongs to its sale: to change it, edit the sale.

`delete_picklist`, `delete_picklist_item` and a changed quantity in
`update_picklist_item` answer 409 when the list belongs to a normal sale that
is not voided: void the sale or return its items, and the stock comes back.
`edit_sale` then changes the list to what the sale still holds. Lists of a
collect-later sale and lists made by hand stay free to change.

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
| `check_numbers` | POST | OWNER only | `wrong`: one sentence for each record that does not add up (at most 100) |
| `list_audit` | POST | AUDIT | Audit log with filters; `PRODUCT_COST_CHANGED` rows only with cost_profit |

## Users Module

| Action | Method | Requires Auth | Summary |
| -------- | -------- | -------------- | --------- |
| `me` | POST | any signed-in account | `user`: the signed-in account itself; a reopened browser asks this |
| `list_users` | POST | USERS | Tenant users |
| `create_user` | POST | OWNER_ONLY | Add staff member |
| `set_user_permissions` | POST | OWNER_ONLY | Toggle feature access |
| `set_user_phone` | POST | OWNER_ONLY | Update contact number |
| `reset_password` | POST | OWNER_ONLY | Reset credentials, by `target_user_id` or else `target_username` |
| `set_user_active` | POST | OWNER_ONLY | Activate/deactivate |
| `delete_user` | POST | OWNER_ONLY | Mark the account deleted; the row stays so every device learns of it |

## Requests and rights

Who may call an action follows the rights table in
`docs/architecture/feature-ownership.md`, not only the page tick; a refusal is
`You may not do this: <label>.`, or `This needs a yes. Use "Ask".`

| Action | Method | Summary |
| -------- | -------- | --------- |
| `ask_request` | POST | Store a wanted change (`sale_lower`, `sale_return`, `pickup_refund`, `stock_lower`, `purchase_lower`); changes nothing. The server writes the line people decide on, with everything a yes would change |
| `list_requests` | POST | One's own, and the open ones of the actions this person may answer |
| `take_back_request` | POST | The asker takes it back |
| `decide_request` | POST | Yes carries it out once; no keeps a note. A yes that stopped half way can be answered or taken back after 3 minutes |

## Licensing Module

| Action | Method | Requires Auth | Summary |
| -------- | ------ | ------------ | ------- |
| `list_devices` | POST | OWNER_ONLY | List device seats |
| `deactivate_device` | POST | OWNER_ONLY | Revoke a device seat |
| `reactivate_device` | POST | OWNER_ONLY | Reactivate a deactivated device (the activation code alone cannot) |
| `backup_pull` | POST | OWNER_ONLY | Pull shop data for a web backup |
| `backup_audit_logs` | POST | OWNER_ONLY | Pull audit logs for a web backup |
| `backup_done` | POST | OWNER_ONLY | Write the BACKUP_EXPORTED audit row |

---

## Action Count Summary

| Module | Public | Feature/self-service | Owner-only | Total |
| -------- | ------ | -------------------- | ------------ | ----- |
| auth | 5 | 1 | 0 | 6 |
| catalog | 0 | 5 | 0 | 5 |
| inventory | 0 | 22 | 4 | 26 |
| procurement | 0 | 19 | 4 | 23 |
| sales | 0 | 7 | 4 | 11 |
| register | 0 | 14 | 2 | 16 |
| warehouse | 0 | 10 | 0 | 10 |
| credit | 0 | 2 | 1 | 3 |
| pickups | 0 | 7 | 1 | 8 |
| bulk_orders | 0 | 11 | 10 | 21 |
| salesman | 0 | 6 | 7 | 13 |
| settings | 0 | 1 | 1 | 2 |
| reporting | 0 | 9 | 0 | 9 |
| users | 0 | 1 | 6 | 7 |
| licensing | 0 | 0 | 3 | 3 |
| **Total** | **5** | **115** | **43** | **163** |

A page's tick also opens the lists that page reads, see "Reads that come with
a page" in [feature-ownership.md](../architecture/feature-ownership.md).

**Pressed again (`request_key`).** Actions that add money or goods without an
id of their own (cash in/out, faktur payment, giving goods, stock changes, a new
store or user) carry a random `request_key`. When the answer is lost and the
person presses again, the browser sends the same key and the server returns the
first answer instead of doing it twice (`api_requests`, kept for a day). While
the first one still runs the answer is HTTP 425.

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
`pos_create_inventory_product{,_multi}` / `pos_sync_apply_inventory_base`.

## Editing a sale, voiding cash

- `edit_sale` — any actor with the `pos` feature; rewrites a completed sale
  through `pos_sale_edit_apply_core`. The server recomputes totals from the
  supplied lines and never trusts client totals.
- `request_cash_void` — cashier or owner; records a PENDING request, or an
  immediate APPROVED decision when the caller is the owner.
- `approve_cash_void` — OWNER_ONLY; backs the Register "Waiting for you" flow.
- `reject_cash_void` — OWNER_ONLY; keeps the movement in drawer totals.

All four are JWT actions only. Approve/reject are listed in `OWNER_ONLY` and
their SQL functions revoke EXECUTE from `anon`/`authenticated`.

### `get_sale_revisions`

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

### `rename_store`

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

## Salesman Module

Loads sold outside the shop's own stock. Money is in minor units, quantities in
milliunits. Errors use the normal `{ ok: false, error }` envelope.

| Action | Who | Answer |
| --- | --- | --- |
| `salesman_book` | `salesman` tick | items, customers, sales, payments, adjustments; `costs` only for an owner |
| `salesman_to_give` | a warehouse tick | released sales that are not given yet, without prices |
| `create_salesman_sale`, `release_salesman_sale` | `salesman` tick | the new sale's id |
| `pay_salesman_sale` | `salesman` tick | An owner's payment counts at once. A worker's waits as `PENDING` |
| `approve_salesman_payment`, `reject_salesman_payment` | owner only | Answers one waiting payment (`payment_id`); approved cash goes into the open drawer, the first answer stays |
| `undo_salesman_payment` | owner only | Undoes a payment that counts (`payment_id`); its cash leaves the Register today |
| `return_salesman_sale` | owner only | Goods of a given sale come back (`return_id`, `quantity_milliunits`, `reason`, `refund`); the money that is now too much goes back the way `refund` says |
| `give_salesman_sale` | a warehouse tick | |
| `undo_give_salesman_sale` | owner only | The goods wait in the Warehouse again (`id`), the money stays; refused once goods came back |
| `save_salesman_item`, `adjust_salesman_item`, `edit_salesman_sale`, `cancel_salesman_sale` | owner only | A sale is in history by itself once it is given and paid; `cancel_salesman_sale` takes a `refund` for how the paid money goes back |

The exact fields are in `CloudSalesmanRepository`
(`backend/dart/pos_cloud_engine`) and `pos_salesman_write`.
