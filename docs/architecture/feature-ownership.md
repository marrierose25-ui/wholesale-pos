# Feature Ownership — Wholesale POS

**Purpose:** Map every feature to its owning module/repository, showing database table ownership, feature-gate vs owner-only action mapping, layering violations, and duplicated shell/navigation implementations.

**Date:** 2026-11-28
**Status:** Updated for the POS inventory backend, SQLite v28, and the current cloud authorization surface; historical violations documented separately.

---

## Architecture Overview (Current)

### Two-Entry-Point Shell Architecture

The application uses a **single shared shell** (`frontend/lib/app_shell.dart` ~1026 lines) with **two entry points**:

| Entry Point | File | Backend | Purpose |
| --- | --- | --- | --- |
| Native | `frontend/lib/main.dart` (~512 lines) | `NativeBackend` | Wraps SQLite repos from `pos_local_engine`; full offline capability |
| Web/PWA | `frontend/lib/main_web.dart` (~55 lines) | `CloudBackend` | HTTP REST calls to `pos-api` Edge Function; no local database |

**Note:** The native shell constructs repositories directly within `NativeBackend`, while the web shell uses `CloudBackend` that implements the same `AppBackend` contract. Both share `PosRoot`, `AuthGate`, and `MainScaffold` from `app_shell.dart`.

### AppBackend Seam

The abstract `AppBackend` class in `backend/dart/pos_contracts/lib/src/backend/app_backend.dart` defines the storage contract. Concrete implementations:

- `frontend/lib/core/backend/native_backend.dart` — Native/SQLite
- `frontend/lib/core/backend/cloud_backend.dart` — Web/HTTP
- `frontend/lib/core/backend/web_local_storage.dart` — Web browser storage helper

---

## Table Ownership Map (SQLite) — As of Schema v49

| Table(s) | Owning Repository | Cross-Module Access | Sync Applicable | Export/Import Status |
| --- | --- | --- | --- | --- |
| `users` | `UserRepository` (`SqfliteUserRepository` in `pos_local_engine`) | `session_store` (settings), `sync_pull_applier` (all three), `sync_outbox` (demo check) | ✅ Yes | ✅ Exported/Imported (except pw_hash/salt stripped) |
| `products` (incl. v37 `pack_units_json` smaller-unit chain — `unit` is the biggest, stock counts in the smallest) | `ProductRepository` (`SqfliteProductRepository`) | `sync_pull_applier`, `data_exporter/importer`, `sqflite_inventory_repository` (sale-screen lookup selects `pack_units_json`) | ✅ Yes | ✅ Exported/Imported |
| `product_categories` (v34) | `ProductRepository` (`SqfliteProductRepository`) — user-defined categories with soft archive | `sync_pull_applier`, `data_exporter/importer` | ✅ Yes | ✅ Exported/Imported |
| `product_images` (v25, rebuilt v34) | `ProductRepository` (`SqfliteProductRepository`) — composite PK `(product_id, image_id)`, legacy backfill `image_id='primary'`, `sort_order=0` | `sync_pull_applier`, `data_exporter/importer` | ✅ Yes | ✅ Exported/Imported |
| `sales`, `sale_items` (incl. v37 `unit_factor_milliunits` billed→smallest-unit snapshot), `sale_payments` (v35), `counters` | `SaleRepository` (`SqfliteSaleRepository`) | `shift_repository` (summary), `finance_repository` (joins), `credit_repository` (reads LOAN tenders for balances), inventory deduction/void restoration inside the sale transaction, `sync_pull_applier`, `data_exporter/importer` | ✅ Yes | ✅ Exported/Imported |
| `pos_customers`, `credit_repayments` (v36) | `CreditRepository` (`SqfliteCreditRepository`) — receivables directory + append-only repayment ledger; balances derived, never stored | `sale_repository` (writes `sales.customer_id` link), `pickup_repository` (LOAN CANCEL rows net the debt), `sync_pull_applier`, `data_exporter/importer` | ✅ Yes | ✅ Exported/Imported |
| `api_requests` (server only) | pos-api router (`index.ts`, `request_key`): the answer of a press, kept a day so the same press counts once | none | ❌ No | ❌ No |
| `sale_pickups` (v46), `sales.collect_later`, `picklist_items.sale_item_id` | `PickupRepository` (`SqflitePickupRepository`; web: `CloudPickupRepository` over the pos-api pickup RPCs) — append-only PICKUP/CANCEL ledger for collect-later sales; `SqfliteSaleRepository` writes initial take-now PICKUP rows inside `saveSale`, `SqflitePicklistRepository.toggleItemTaken` appends a PICKUP for linked auto-picklist lines | `sale_repository` (initial pickups, void netting), `shift_repository` (CASH refund netting), `credit_repository`/`reporting_repository` (cancel-aware balances/reports), `sync_pull_applier`, `data_exporter/importer` | ✅ Yes | ✅ Exported/Imported |
| `bulk_orders`, `bulk_order_lines`, `bulk_order_takes`, `bulk_order_payments` (v48) | `BulkOrderRepository` (`SqfliteBulkOrderRepository` in `pos_local_engine`; web: `CloudBulkOrderRepository` over the pos-api bulk-order actions) — a big sale paid later: owner check → release lifecycle, lines carry list/unit/workers prices, append-only TAKE/RETURN take ledger posts `BULK_ORDER_*` stock operations through `stock_posting`, append-only PAYMENT/REFUND ledger split items/workers parts | `credit_repository` (unpaid items balance joins receivables), `shift_repository` (drawer nets CASH payments/refunds), `reporting_repository` (checked-order revenue + dashboard stats), `sync_pull_applier`, `data_exporter/importer` | ✅ Yes | ✅ Exported/Imported |
| `faktur_cities` (v52), `bulk_customers`, `bulk_customer_prices` (v51) | `BulkOrderRepository` — the owner's faktur customer list (one city each), and city list. `bulk_customer_prices` is unused since Round 6 | `sync_pull_applier`, `data_exporter/importer` | ✅ Yes | ✅ Exported/Imported |
| `salesman_items`, `salesman_item_costs`, `salesman_customers`, `salesman_sales`, `salesman_payments`, `salesman_adjustments` (v54) | `SalesmanRepository` (`SqfliteSalesmanRepository`; web: `CloudSalesmanRepository` over the pos-api Salesman actions) — loads sold outside the shop's own stock, register and reports; rules in `pos_core/salesman.dart` | `sync_pull_applier`, `data_exporter/importer` | ✅ Yes (`salesman_item_costs` only to an owner) | ✅ Exported/Imported |
| `shop_profile` (v49) | `ShopProfileRepository` (`SqfliteShopProfileRepository` in `pos_local_engine`; web: `CloudShopProfileRepository` over `get_shop_profile` / `save_shop_profile`) — single owner-saved printed-document header (name, phone, address, TIN, footer note, logo PNG); local save is owner-only and enqueues the `shop_profile` outbox entry in the same transaction | `sync_pull_applier`, `data_exporter/importer`, printing (`printHeaderLoader` reads it) | ✅ Yes | ✅ Exported/Imported |
| `shifts`, `cash_movements`, `cash_movement_photos` | `ShiftRepository` (`SqfliteShiftRepository`) | `sale_repository` (summary), `finance_repository` (reads), `sync_pull_applier`, `data_exporter/importer` | ✅ Yes | ✅ Exported/Imported |
| `finance_categories`, `finance_entries` | `FinanceRepository` (`SqfliteFinanceRepository`) | `sync_pull_applier`, `data_exporter/importer` | ✅ Yes | ✅ Exported/Imported |
| `picklists`, `picklist_items`, `picklist_customers` | `PicklistRepository` (`SqflitePicklistRepository`) | `sync_pull_applier` | ✅ Yes | ✅ Exported/Imported |
| `stores`, `store_inventory`, `stock_movements` | `InventoryRepository` (`SqfliteInventoryRepository`) for balances/lookup; `SaleRepository` writes sale-linked movements atomically | `sync_pull_applier`, `data_exporter/importer` | ✅ Yes | ✅ Exported/Imported |
| `stock_operations`, `stocktake_lines` (v31) | `StockOperationsRepository` (`SqfliteStockOperationsRepository`; web: `CloudStockOperationsRepository` over the pos-api `stock_*` / `stocktake_*` actions since 2026-12-13) — adjustments, transfers, stocktakes; writes `stock_movements` operation legs atomically | `sync_pull_applier`, `data_exporter/importer` | ✅ Yes | ✅ Exported/Imported |
| `suppliers`, `purchase_orders`, `purchase_order_lines`, `purchase_receipts`, `purchase_receipt_lines` (v32) | `SupplierRepository` / `PurchaseOrderRepository` / `PurchaseReceiptRepository` (`Sqflite*` in `pos_local_engine`; web: `CloudSupplierRepository` / `CloudPurchaseOrderRepository` / `CloudPurchaseReceiptRepository` over the pos-api procurement actions since 2026-12-13) — suppliers, PO lifecycle, atomic partial receiving; a receipt writes its `stock_operations`/`stock_movements` legs inside the same transaction and is the sole outbox owner for that posting | `sync_pull_applier` | ✅ Yes | ✅ Exported/Imported (DB-02 fix) |
| `direct_purchases`, `direct_purchase_lines` (v33) | `DirectPurchaseRepository` (`SqfliteDirectPurchaseRepository` in `pos_local_engine`; web: `CloudDirectPurchaseRepository` over pos-api `create_direct_purchase` since 2026-12-13) — immediate buy-and-stock with no supplier or PO; `createPurchase` writes header + lines + POSTED `stock_operations`/`stock_movements` legs + sole `direct_purchase` outbox entry in one transaction | `sync_pull_applier`, `data_exporter/importer` | ✅ Yes | ✅ Exported/Imported (v33+; `stock_operations`/`stocktake_lines` ride along so `stock_movements.operation_id` stays valid) |
| `devices` | `LocalDatabase.registerCurrentDevice()` | `sync_pull_applier`, `data_exporter/importer` | ✅ Yes (device id only) | ✅ Exported/Imported |
| `audit_logs` | `SaleRepository`, `ShiftRepository`, `FinanceRepository` (write via audit helper) | `sync_pull_applier`, `data_exporter/importer` | ✅ Yes | ✅ Exported/Imported |
| `settings` | `SettingsSessionStore` (wraps `LocalDatabase` KV helpers) | All features (read), owner only (write) | ❌ No | ✅ Exported/Imported (excluding 5 stripped keys) |
| `sync_outbox` | `SyncOutbox` (enqueue from all repos) | `SyncOutboxRepository`, `SyncPullApplier` | ✅ Yes | ❌ Not in export (plumbing table) |

**Business Tables:** users, products, shop_profile, product_categories, product_images, sales, sale_items, sale_payments, sale_pickups, bulk_orders, bulk_order_lines, bulk_order_takes, bulk_order_payments, pos_customers, credit_repayments, shifts, cash_movements, cash_movement_photos, finance_categories, finance_entries, picklists, picklist_items, picklist_customers, stores, store_inventory, stock_movements, stock_operations, stocktake_lines, suppliers, purchase_orders, purchase_order_lines, purchase_receipts, purchase_receipt_lines, direct_purchases, direct_purchase_lines, devices, audit_logs, counters

**Infrastructure Tables:** settings, sync_outbox

**Source Path:** All repositories are now in:

- `backend/dart/pos_local_engine/lib/src/repositories/` — SQLite implementations
- `backend/dart/pos_cloud_engine/lib/src/repositories/` — HTTP implementations
Domain entities (`Sale`, `SaleItem`, `VoidRequest`, `Shift`, `Product`, `User`, `FinanceEntry`, `FinanceCategory`, `Picklist`, `PicklistItem`, `PicklistCustomer`, `Device`) live in `backend/dart/pos_core/lib/src/modules/`.

**Cloud ownership (Stage 1 consolidation):** `pos_cloud_engine` is the single
authoritative implementation of cloud repositories and `pos-api` transport
(`CloudApiClient` + the six domain repositories + `CloudReportingRepository`).
`frontend/lib/core/cloud/` duplicate implementations were deleted;
`CloudBackend` (`frontend/lib/core/backend/cloud_backend.dart`) is now only the
web composition adapter — it builds the package repositories over one shared
`CloudApiClient`, owns `WebSessionStore`/localStorage/activation/device-id
wiring, and keeps `reporting => null` (reporting stays reachable through
`CloudSaleRepository`'s compatibility delegates; a dedicated
`CloudReportingRepository` injection is a documented future improvement, not a
behavior change).

---

## Layering Violations — Historical (Pre-Stages 1-3)

**Status:** ALL FIVE violations below are **HISTORICAL FINDINGS** from pre-migration code. All violating files were deleted during the Stages 1-3 domain extraction. The current architecture has **no active layering violations**.

| Historical File | Import Path | Status | Resolution |
| --- | --- | --- | --- |
| `core/repositories/sale_repository.dart` | → `features/sales/{sale,sale_item,shift,void_request}.dart` | **DELETED** — file moved to `pos_local_engine` | Fixed by extracting domain models to `pos_core` |
| `core/repositories/shift_repository.dart` | → `features/sales/shift.dart` | **DELETED** | Fixed by extracting `Shift` to `pos_core` |
| `core/cloud/cloud_sale_repository.dart` | → `features/sales/{sale,sale_item,void_request}.dart` | **DELETED** | Fixed by using `pos_core` domain models |
| `core/cloud/cloud_shift_repository.dart` | → `features/sales/shift.dart` | **DELETED** | Fixed by using `pos_core` domain models |
| `core/backend/cloud_backend.dart` | → `features/web/{web_activation_gate,web_settings_screen}.dart` | **DELETED** | Fixed by constructing widgets in shell instead |

**Current Status:** All domain models (`Sale`, `SaleItem`, `VoidRequest`, `Shift`, `Product`, `User`, etc.) now reside in `backend/dart/pos_core/lib/src/modules/{sales,register,catalog,users,finance,warehouse}/domain/entities/`. The `pos_core` package has zero dependencies on `features/`. Feature widgets depend on `pos_core` for models — correct direction.

**Verification:** Grep search for `import.*features` or `import.*Features` in `backend/dart/` and `frontend/lib/core/` returns zero matches. The `app_shell.dart` imports `features/*` for UI widgets, which is the correct direction (features depend on app, not vice versa).

---

## Shell Implementation — Corrected Understanding

Contrary to earlier documentation, there is **ONE shared shell** with **TWO entry points**:

| Aspect | Native Shell | Web Shell |
| --- | --- | --- |
| Entry Point | `lib/main.dart` (~512 lines) | `lib/main_web.dart` (~55 lines) |
| Shared Code | `lib/app_shell.dart` (~1026 lines) | `lib/app_shell.dart` (same file) |
| Backend | `NativeBackend` → `pos_local_engine` SQLite | `CloudBackend` → `pos-api` HTTP |
| Navigation | `_NavItem`, `_ShellDestination` defined in main.dart | SAME — defined in app_shell.dart |
| Device License | Required, Ed25519 | None (tenant from activation code) |
| Offline | Full SQLite | None (all API calls) |

**Phones (below 600 px, Dec 2026):** both shells use `core/shell/phone_frame.dart`:
a floating bottom pill (Dashboard, POS, Faktur, Register), a ☰ button on the
main pages that opens a side menu with every page, and one header per page. The shared phone parts are
in `core/theme/ui_kit/`: `phone_kit.dart` (rows, one big number, bottom
buttons), `phone_line.dart` (cart line with its sheet) and `phone_band.dart`
(cards become full-width bands). From 600 px up nothing changed. Both apps put
`core/shell/typing_room.dart` around every page: with the keyboard open on a
sideways phone the page keeps 300 points of height and scrolls.

**Convergence Status:** The `app_shell.dart` is used by both entry points. Feature additions only require changes to `app_shell.dart`; the entry points simply construct different backend implementations. Full seam convergence (where NativeBackend uses pos_contracts interfaces) is deferred to later stages.

---

## Feature-Gate Authorization Matrix (`ACTION_FEATURES`)

| Action(s) | Required Permission | Feature | API Module |
| --- | --- | --- | --- |
| `dashboard_summary`, `revenue_trend` | `dashboard` | Dashboard | pos-api |
| `list_products`, `next_receipt_number`, `insert_sale`, `request_void`, `list_sellable_stores`, `search_pos_products` | `pos` | Cashier catalogue lookup / Sales | pos-api |
| `list_credit_customers`, `save_credit_customer`, `delete_credit_customer` | `pos` | Customer directory | pos-api |
| `save_product`, `update_product`, `deactivate_product`, `reactivate_product` | `inventory` | Catalogue management | pos-api |
| `get_shift`, `ensure_shift` | `register` or `pos` (a sale needs its drawer) | Shift / Register | pos-api |
| `register_snapshot`, `open_shift`, `close_shift`, `add_cash_movement`, `shift_summary` | `register` | Shift / Register | pos-api |
| `finance_*` | `finance` | Finance | pos-api |
| `list_picklists`, `get_picklist_items`, `create_picklist`, `update_picklist_items`, `update_picklist_item`, `toggle_picklist_item` | `warehouse`, `warehouse_fill` | Picklists/Customers | pos-api |
| `delete_picklist_item`, `delete_picklist`, `get_customers`, `add_customer` | `warehouse`, `warehouse_fill` | Picklists/Customers | pos-api |
| `list_stores`, `create_store`, `set_store_pos_deduction`, `delete_store`, `list_inventory`, `create_inventory_product`, `save_product_image` | `inventory` | Inventory management | pos-api |
| `search_sales` | `history`, `register_history` | Sales history | pos-api |
| `report_summary` | `reports` | Reporting | pos-api |
| `report_profit_summary`, `report_profit_by_day`, `report_item_profit`, `report_inventory_value`, `report_stock_losses` | `reports` **and** `cost_profit` | Cost-aware profit / inventory value / stock loss (Task 2.1) | pos-api |
| `list_waiting_pickups`, `record_pickup`, `pickup_history` | `pickups` | Collect-later pickups (F1) | pos-api |
| `cancel_pickup_remainder` | `pickups` | ቀሪ እቃ refund (D5) | pos-api |
| `swap_collect_later` | **OWNER_ONLY** (+ `pickups` re-checked inside the RPC) | ቀሪ እቃ swap (F1) | pos-api |
| `list_bulk_orders`, `get_bulk_order` | `bulk_orders` **or** `bulk_orders_take` | Bulk orders read (F2) | pos-api |
| `save_bulk_order` | `bulk_orders` | Bulk order entry/edit (F2) | pos-api |
| `take_bulk_order_line` | `bulk_orders_take` | Worker take tick on released orders (F2) | pos-api |
| `list_bulk_customers`, `list_faktur_cities` | `bulk_orders` | Faktur customers and cities read (Round 5) | pos-api |
| `bulk_order_leave_for_pickup` | `bulk_orders_take` | Leave the rest of a faktur for pickup (Round 5) | pos-api + SQL |
| `save_faktur_city`, `delete_faktur_city`, `move_bulk_customer`, `faktur_pay`, `save_bulk_customer`, `remove_bulk_customer` | **OWNER_ONLY** | Faktur cities, customers and payments | pos-api + SQL |
| `purchase_void_check`, `request_purchase_void` | `inventory` | Preview a purchase void and ask the owner (Round 6) | pos-api + SQL |
| `void_purchase`, `approve_purchase_void`, `reject_purchase_void` | **OWNER_ONLY** | Void a purchase or decide a request (Round 6) | pos-api + SQL |
| `send_again` | **OWNER_ONLY** | The next pull brings a sale or purchase whose offline void the shop decided otherwise | pos-api + SQL |
| Sale to Home/Giveaway (`giveaway`) | `pos` | Free goods with a reason; price 0, no payment, cost on "Given away" (Round 6) | sales repositories + SQL |
| `salesman_book`, `create_salesman_sale` | `salesman` | Read the Salesman book (bought price and profit for an owner only) and add a sale | pos-api + SQL |
| `salesman_to_give`, `give_salesman_sale` | `warehouse`, `warehouse_fill` **or** `bulk_orders_take` | Released Salesman sales in Warehouse | pos-api + SQL |
| `save_salesman_item`, `adjust_salesman_item`, `edit_salesman_sale`, `release_salesman_sale`, `pay_salesman_sale`, `cancel_salesman_sale`, `archive_salesman_sale` | **OWNER_ONLY** | Loads, prices, release, payment, cancel, history | pos-api + SQL |
| `bulk_orders_report` | `reports` | Bulk orders report (F2) | pos-api |
| `release_bulk_order`, `archive_bulk_order` | `bulk_orders` | Release or archive a faktur | pos-api + SQL |
| `unrelease_bulk_order`, `untake_bulk_order_line`, `set_bulk_order_rest_moved` | **OWNER_ONLY** | Undo release, return goods or move the rest | pos-api + SQL |
| `cancel_bulk_order_lines` | `bulk_orders` or `pickups` for ቀሪ እቃ goods, otherwise **OWNER_ONLY** | Cancel untaken quantities | pos-api + SQL |
| `list_users` | `users` | Staff management | pos-api |
| `list_audit` | `audit` | Audit log | pos-api |
| `get_shop_profile` | any signed-in user (empty feature list) | Printed shop header read (F3) | pos-api |
| `save_shop_profile` | **OWNER_ONLY** | Printed shop header save (F3) | pos-api + SQL |
| `shift_history`, `list_cash_movements` | `register_history` | Shift history / Cash movements | pos-api |

**One list of rights per side.** `kFeatures` (frontend) and `kFeatureOrder`
(`pos_contracts`, what a PC or phone saves) must be equal; `FEATURE_KEYS` in
`authorization.ts` is the server's only list. A right missing from one of them
is dropped without a word when the owner presses Save, so
`features_test.dart` and `router_test.ts` compare them.

**Reads that come with a page (2026-12-25).** The apps read every list from
the device, so a page opened by one tick shows all of it. The browser asks the
server, which refused some of these lists, and the page then showed zeros.
These reads are therefore also open to the tick that opens the page (writes are
unchanged; costs stay hidden without `cost_profit`). On the device the same
goes for the lists of sales (`dashboard`, `reports`) and of cash in and out
(`reports`):

| Tick | Also reads |
| --- | --- |
| `dashboard` | `report_summary`, `search_sales`, `list_credit_customers`, `list_bulk_orders`, `get_bulk_order`, `list_bulk_customers`, `list_faktur_cities`, `list_waiting_pickups` |
| `reports` | `search_sales`, `list_direct_purchases`, `list_purchase_receipts`, `list_inventory`, `list_cash_movements`, `list_waiting_pickups` |
| `history`, `register_history` | `list_credit_customers`, `list_bulk_orders`, `get_bulk_order` |
| `purchased` | `list_stores` ("New purchase" shows only with `inventory`) |
| `bulk_orders`, `bulk_orders_take` | `list_credit_customers`, `list_sellable_stores`, `search_pos_products` |
| `bulk_orders_take` | `list_picklists`, `get_picklist_items`, `get_customers` (the Warehouse page) |
| `pickups` | `list_bulk_customers`, `list_faktur_cities`, `list_sellable_stores` |
| `warehouse`, `warehouse_fill` | `list_bulk_orders`, `get_bulk_order`, `list_bulk_customers`, `list_faktur_cities`, `list_credit_customers`, `list_sellable_stores`, `get_customers` |

The five `pos_report_*` functions are the one place where a single tick is not
enough, so they live in `COST_REPORTS` (not `ACTION_FEATURES`, which unlocks on
ANY listed tick): a caller needs `reports` to reach the screen and
`cost_profit` to see cost. The SQL functions repeat the same pair of checks,
and EXECUTE on every one of them (and on their `pos_report_sale_revenue_lines`
/ `pos_report_stock_loss_totals` sources and `pos_cost_value_minor`) is revoked
from PUBLIC, `anon` and `authenticated` — only `service_role`, which `pos-api`
uses after verifying the JWT, can call them. Natively the same methods FAIL
CLOSED: a null or empty `userId` is refused exactly like an account without
`cost_profit`, so a caller cannot skip the gate by omitting the user.
Their one-row `pos_cost_tracking` table holds the moment cost-aware profit
reporting began (stamped when `20270115000000_reporting_pnl.sql` ran); the
till's equivalent is the `profit_tracking_started_at` setting.

`cost_profit` is deliberately absent from `ACTION_FEATURES`: it is a
data-visibility tick, not an action gate. pos-api strips `avg_cost_mm` /
`unit_cost_mm` (and any profit/inventory-value figure) from read responses
unless the actor is OWNER or holds the tick (`Ctx.canSeeCosts`); the native
item-detail screen gates the same rows through `canSeeCosts(User)`.
`bought_price_minor_units` is a cost field too: pos-api product writes and
the product-create/sync SQL functions ignore it for actors without the
tick, and the product wizard hides the field while preserving the stored
value.

Known limitation (accepted this round): native tills still receive
`avg_cost_mm` through sync pull — the pull is all-table (SEC-01) and is
not filtered per actor — so on native the gate is UI-only; the server-side
stripping protects the pos-api/web surface.

---

## Owner-Only Actions (`OWNER_ONLY`)

Actions that reject any non-owner role with HTTP 403:

| Action(s) | Description | Enforced By |
| --- | --- | --- |
| `create_user`, `set_user_permissions`, `set_user_phone`, `reset_password`, `set_user_active`, `delete_user` | User management | pos-api middleware |
| `void_sale`, `approve_void`, `reject_void`, `list_void_requests` | Void sales and hydrated void-review data | pos-api middleware |
| `list_inventory_conflicts`, `resolve_inventory_conflict` | Inventory reconciliation | pos-api middleware |
| `list_devices`, `deactivate_device` | Device/license administration | pos-api middleware |
| `save_shop_profile` | Shop printed-header profile (printing, F3) | pos-api middleware + SQL owner check |

---

## Printing (F3)

Printing is a frontend-only feature (`frontend/lib/core/printing/`): A4 PDF
templates (`bulk_order`, `sale_receipt`, `pickup_slip`, `purchase`,
`shift_close`, `credit_statement`, `monthly_report`) plus the generic
`print_table` used by every `HistoryTable` and Reports tab, with Print and
Save PDF actions. It owns no business table other than `shop_profile`, which
is owner-only for writes (owner check in `SqfliteShopProfileRepository`,
pos-api `OWNER_ONLY`, and the SQL RPC/sync branch). Prints show final prices
only (no list price, discount or cost); cost/profit columns and the monthly
report entry appear only for users who can see costs (`canSeeCosts`: owner or
`cost_profit`). The pickup slip never names who recorded the pickup.

## UI kit + history engine + feedback (Round 3, phase A)

- `frontend/lib/core/theme/app_design.dart` owns the Round 3 tokens (surfaces,
  text, status-chip pairs, money tones, card/field/pill metrics) for both
  palettes; Outfit remains the single font family.
- `frontend/lib/core/theme/ui_kit/` is the one import for shared screen
  furniture: `AppTopBar`, `RoundIconButton`, `MoreMenu`, `AppPillBar`,
  `AppSegmented`, `StatusChip`, `BusyButton`, `FieldBox`, `SearchBox` and the
  period/KPI restyling. Every inner screen under `frontend/lib/features/**`
  uses `AppTopBar`; extra secondary actions live in `MoreMenu`.
- `frontend/lib/core/shell/refresh.dart` owns the ↻ button (`RefreshButton`) of
  every page whose numbers another device can change, and `refreshNow`, which
  pull-to-refresh uses too: it shows what is on this device, runs one sync round
  (native only, `fetchFromOtherDevices` set by `main.dart`) and shows the page
  again when something came. Pages that are typed into (faktur editor, new
  purchase, item form, sale edit, Transfer / Adjust / Stocktake) have none.
- POS (`NewSaleScreen`, embedded): a customer or store chosen without an item is
  dropped when the page is left (another tab, More or a pushed page). A sale
  with an item stays until ↻, which asks first.
- `frontend/lib/core/feedback/` owns `showResult` (green ✓ auto-close / red ✗
  with OK), `friendlyError` (plain-language error mapping) and `runAction`
  (one-call action + result). No raw exception text, SQL or stack traces are
  shown to users.
- `frontend/lib/core/history/` owns the pure-Dart history model/source and
  the shared `HistoryScreen`, `HistoryCard` and `HistoryPreviewScaffold`;
  later phases plug their sale/bulk-order/pickup screens into this seam
  instead of rebuilding grids and previews. `data_kit/history_table.dart`
  stays the table widget inside previews.

## Settings Keys Per Feature

| Key | Retained in Export/Import | Feature(s) Using | Write Permission | Read Permission |
| --- | --- | --- | --- | --- |
| `theme_mode` | ✅ | Settings screen | Write: owner | Read: all |
| `remember_login` | ✅ | Settings screen | Write: owner | Read: all |
| `demo_password_version` | ✅ | Auth, settings | Write: owner | Read: all |
| `login_guard:dashboard` | ✅ | Dashboard | Write: owner | Read: owner |
| `login_guard:register` | ✅ | Register | Write: owner | Read: owner |
| `login_guard:finance` | ✅ | Finance | Write: owner | Read: owner |
| `login_guard:warehouse` | ✅ | Warehouse | Write: owner | Read: owner |
| `login_guard:sales` | ✅ | Sales | Write: owner | Read: owner |
| `login_guard:reports` | ✅ | Reports | Write: owner | Read: owner |
| `login_guard:audit` | ✅ | Audit | Write: owner | Read: owner |
| `sync_cursor:*` (22 keys) | ❌ Deleted on restore | Sync | Write: system | Read: system |
| `license_code` | ❌ Lost on restore | Licensing | Write: owner | Read: owner |
| `activation_code` | ❌ Lost on restore | Licensing | Write: owner | Read: owner |
| `device_hw_uuid` | ❌ Lost on restore | Licensing | Write: system | Read: system |
| `device_install_uuid` | ❌ Lost on restore | Licensing | Write: system | Read: system |
| `auth_session` | ❌ Lost on restore | Auth | Write: system | Read: system |
| `profit_tracking_started_at` | ✅ | Average-cost foundation (v45) | Write: system (once, at upgrade/create or pre-v45 restore) | Read: system |

**Export behavior:** `DataExporter.exportToJson` deliberately strips license_code, activation_code, device_hw_uuid, device_install_uuid, auth_session, drive_backup and every actor_grant:*. Password hashes and salts are also stripped per F-8.

---

## Export/Restore Behavior Summary

- **JSON export** (`backend/dart/pos_local_engine/lib/src/utils/data_exporter.dart`): Reads all settings keys, deliberately strips license_code, activation_code, device_hw_uuid, device_install_uuid, auth_session, drive_backup and every actor_grant:*. Password hashes and salts are also stripped. Schema v28 includes `stock_movements` with their balances.
- **JSON restore** (`backend/dart/pos_local_engine/lib/src/utils/data_importer.dart`): Writes all non-stripped keys. sync_cursor keys are deleted on restore. Known losses: license_code and activation_code (B-5). Movement identities are restored so a replayed sale cannot deduct twice.
- **Google Drive backup**: `DriveBackup` (`frontend/lib/core/backup/drive_backup.dart`), native only: the same file, compressed, daily to the owner's Drive; setting key `drive_backup`.
- **Migration-safety backup**: Automatic `.bak` created in `onConfigure` before any migration.

---

## Feature Cross-Referencing

| Feature | Owning Module | Depends On | Is Depended On By |
| --- | --- | --- | --- |
| **Sales** | `SaleRepository` | `ShiftRepository`, `FinanceRepository`, `CreditRepository` (loan link) | Dashboard, Register, Audit, Credit |
| **Credit** | `CreditRepository` | `SaleRepository` (reads LOAN tenders), `ShiftRepository` (drawer attribution) | Sales (loan remainder picker), Dashboard, Audit |
| **Register** | `ShiftRepository` | `SaleRepository` | Dashboard, Audit |
| **Dashboard** | Multiple repos read | `SaleRepository`, `FinanceRepository`, `PicklistRepository`, `ShiftRepository` | Register, Audit |
| **Finance** | `FinanceRepository` | `SaleRepository` (via joins) | Settings |
| **Warehouse/Picklists** | `PicklistRepository` | None (local-only) | — |
| **Inventory/POS stock** | `InventoryRepository` + `PosInventoryRepository` | `ProductRepository`, `SaleRepository`, sync pull | Sales, Dashboard, Audit, Purchasing |
| **Product categories / images** | `ProductRepository` | `sync_pull_applier` | Inventory, Sales, Dashboard |
| **Procurement/Purchasing** | `SupplierRepository` + `PurchaseOrderRepository` + `PurchaseReceiptRepository` | `InventoryRepository` (stores), `ProductRepository` (catalogue), sync pull | Inventory (entry point), Dashboard, Audit |
| **Users/Staff** | `UserRepository` | `SessionStore`, `LocalDatabase` | pos-api, settings |
| **Settings** | `LocalDatabase` KV | All features (read) | All features (write via owner) |
| **Auth** | `UserRepository` + `SessionStore` | pos-api (JWT verification) | All features |
| **Licensing** | `LocalDatabase` + Ed25519 | pos-api | — |

---

## Notes

1. **Single source of truth for server schema:** `backend/supabase/migrations/` (timestamped files; see its README for the full list). The old `docs/*.sql` drafts were removed on 2026-12-13.
2. **Domain entities in pos_core:** `Sale`, `SaleItem`, `SalePayment`, `VoidRequest`, `Shift`, `Product`, `User`, `FinanceEntry`, `FinanceCategory`, `Picklist`, `PicklistItem`, `PicklistCustomer`, `Device`, `PosCustomer`, `CreditRepayment` — all in `backend/dart/pos_core/lib/src/modules/`.
3. **No active layering violations:** All 5 previously-documented violations were from deleted pre-migration files; resolved in Stages 1-3.
4. **Feature-gate vs owner-only:** `ACTION_FEATURES` controls feature-based access; the `OWNER_ONLY` actions in `pos-api/shared/authorization.ts` (voids and the void queue, inventory conflicts, store POS-deduction/auto-picklist switches, user administration, `delete_credit_customer`, device list/deactivate/reactivate, `swap_collect_later`) always reject non-owners. POS lookup permission does not grant catalogue, stock, store, or conflict-management mutations.
5. **Shell convergence:** `app_shell.dart` is shared; entry points differ only in backend construction. Full seam convergence deferred.
6. **Purchasing UI:** `frontend/lib/features/purchasing/` (hub + supplier forms, PO detail/form, receiving, receipt detail) is reached from a header button inside `InventoryScreen`, rendered only when the backend exposes all three procurement repositories (`AppBackend.suppliers`/`purchaseOrders`/`purchaseReceipts`) — the web `CloudBackend` leaves them null, so the entry point never appears there. Writes are gated by the same `inventory` feature tick the repositories enforce; the UI itself performs no SQL, stock mutation, or outbox writes. Purchase orders never move stock — only `postReceipt` does, atomically with its `PURCHASE_RECEIPT` stock operation; receipts are immutable in the UI (no edit/delete/reversal affordances). The Direct Purchase form (items → store → notes/review; no payment-method step — every purchase records `CASH`) shares the hub entry point but is gated separately on `AppBackend.directPurchases` (`SqfliteDirectPurchaseRepository` natively; `CloudDirectPurchaseRepository` is an unsupported stub and web `CloudBackend` leaves the getter null, so the "Direct purchase" button hides when the repo is absent — e.g. tests or partial backends). Confirm posts through `DirectPurchaseRepository.createPurchase` with a caller-supplied idempotency key; the UI performs no SQL, stock mutation, or outbox writes.
7. **Settings export:** 5 keys stripped from JSON export; password hashes/salts also stripped.
8. **Checkout & customer surfaces:** `NewSaleScreen` is a two-step route (store/items/customer → payment); every sale requires a `pos_customers` directory entry — `Berari` (`id = 'walk-in'`) is the fixed walk-in customer: never renamed, never deleted, no phone, no credit, for the owner too (enforced in the repository, pos-api and SQL). `CustomersScreen` (`features/customers/`) is the directory CRUD surface; `CreditScreen` remains the receivables desk. Both tabs gate on the `pos` tick and share `CreditRepository`; the UI performs no SQL — all writes flow through the repository contracts.
9. **Data screens (Phase 3):** `frontend/lib/core/theme/data_kit/` is the one shared data-screen kit (`PeriodButton` + `PeriodController`, `KpiTile`/`KpiGrid`, `DataList`, `AmountText`, `EmptyState`, `SectionCard`, `DataBarChart`, `DataTypography`), built on `AppDesign` tokens for light and dark; pills now come from `core/theme/ui_kit/app_pill.dart`. `DashboardScreen` and `ReportsScreen` read every figure through `ReportingRepository` (Task 2.1) and the existing contract methods; cost-aware tiles, tabs and profit calls are gated by `canSeeCosts` (owner or `cost_profit` tick), and `CloudBackend.reporting` serves the same contract on web. History, audit, finance, credit, purchased and POS screens use the same kit and a shared period controller (history screens keep their all-time default); the audit log maps existing action codes to plain-language rows without changing what is logged. Explanatory subtitle/helper text was removed from screens per E8. Phase 3 follow-ups: Purchased uses the same shared `PeriodButton` ranges; Sales/Register/Warehouse history use sticky `DataDayHeader` + `DataListRowTile` rows over the unchanged day drill-downs; the dashboard chart overlay is labelled `Gross profit` and the P&L per-day column is `Net profit`.

## Round 3 finish ownership notes

| Concern | Owner | Notes |
| --- | --- | --- |
| Auth layout | `frontend/lib/features/auth/auth_frame.dart` | Shared by `LoginScreen` and `ActivationScreen`; the screens own only their fields and submit logic. |
| Reports | `frontend/lib/features/reports/reports_screen.dart` | Reads `ReportingRepository` plus optional `BulkOrderRepository`, `ShiftRepository` and `PickupRepository`; no direct SQL. |
| Print documents | `frontend/lib/core/printing/print_document.dart` | The single source of the header, parties box, totals, dashed reminder, signature and footer chrome; templates supply sections only. |
| Day report | `frontend/lib/core/printing/templates/day_report_print.dart` | Loads a register day, sales, movements, voids and revisions through repositories; both shells pass the same print callback. |
| Workers' pay window | `showWorkersPayDialog` in `frontend/lib/features/register/register_kit.dart` | Purchase opens its items, Faktur opens the customers (grouped by customer id in `workersPayByPerson`, `pos_core`), a customer opens what was loaded for them. A workers' pay cash out in the Register and its history shows the same for that one payment (`WorkersPayRepository.payment`: what was earned since the payment before it). Every level prints what it shows through `frontend/lib/core/printing/templates/workers_pay_print.dart`. Web reads the customer from `buyer_id` / `buyer_name` on the takes of `get_workers_pay`. |
| Sale revisions | `get_sale_revisions` in pos-api + `SaleRepository.getSaleRevisions` | Tenant-scoped; owner or the sale's cashier. Local and cloud return the same shape. |
| Store rename | `InventoryRepository.renameStore` | Local writes an outbox row; cloud calls `rename_store`; pos-api performs the duplicate check and audit. |
| Register day grouping | `SqfliteShiftRepository.listRegisterDays` | UTC+3 (Addis) local day grouping on all six event sources; server `pos_register_days` uses the same calendar. |
| Pickup cancellation | `PickupRepository.cancelRemainder` / `pos_pickup_cancel_core` | The whole waiting quantity may be cancelled; warehouse picklist lines are reduced inside the same transaction. |
| Shell navigation | `frontend/lib/main.dart` and `frontend/lib/app_shell.dart` | Both compute the "To take" badge from `BulkOrderRepository` and render the same white sidebar / green selected pill. |
