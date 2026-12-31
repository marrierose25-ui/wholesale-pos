# Feature ownership

Which code owns each page, table and right.

## The app

One shell, two ways in:

| Entry | Backend | Where |
| --- | --- | --- |
| `lib/main.dart` | `NativeBackend`: SQLite repositories, sync, Drive backup | Windows, Android |
| `lib/main_web.dart` | `CloudBackend`: `pos-api` over HTTP, no local database | Browser |

`lib/app_shell.dart` owns sign-in, the menu, the page frame and the open pages.
`main.dart` adds only what a device has more: sync, the license and the start of
the database. A page gets everything it needs from `AppBackend`
(`lib/core/backend/app_backend.dart`), whose contract is in `pos_contracts`.

Below 600 points wide the frame is `core/shell/phone_frame.dart`: a bottom pill
with five pages (Dashboard, POS, Faktur, Register, Salesman), a ☰ menu with the
other pages, one header per page.
`core/shell/typing_room.dart` keeps a page usable with the keyboard open on a
sideways phone.

## Tables

Every table below syncs and is in the backup, unless it says otherwise. Local
code is in `pos_local_engine/lib/src/repositories/`, the web's in
`pos_cloud_engine`. The schema is `pos_local_engine/lib/src/database/schema.dart`
and `backend/supabase/migrations/`.

| Tables | Owner | Page |
| --- | --- | --- |
| `users` | `UserRepository` | Users, sign-in. Hashes are never in a backup. |
| `devices` | `LocalDatabase`, `licensing` function | Settings > My devices |
| `products`, `product_categories`, `product_images` | `ProductRepository`, `ProductImageRepository` | Inventory. Stock counts in the smallest unit; `pack_units_json` holds the others. |
| `stores`, `store_inventory`, `stock_movements`, `inventory_sync_conflicts`, `inventory_stock_adjustments` | `InventoryRepository`; every change of stock goes through `stock_posting.dart` | Inventory |
| `stock_operations`, `stocktake_lines` | `StockOperationsRepository` | Adjust, Transfer, Stocktake |
| `direct_purchases`, `direct_purchase_lines`, `purchase_revisions` | `DirectPurchaseRepository` | Purchased |
| `suppliers`, `purchase_orders`, `purchase_order_lines`, `purchase_receipts`, `purchase_receipt_lines` | `SupplierRepository`, `PurchaseOrderRepository`, `PurchaseReceiptRepository` | No page of their own |
| `sales`, `sale_items`, `sale_payments`, `void_requests`, `sale_revisions`, `sale_payment_changes`, `counters` | `SaleRepository` | POS, Sales history |
| `sale_pickups` | `PickupRepository` (a sale writes its first rows itself) | ቀሪ እቃ |
| `pos_customers`, `credit_repayments` | `CreditRepository`; balances are worked out, never stored | Customers |
| `shifts`, `cash_movements`, `cash_movement_photos` | `ShiftRepository` | Register |
| `workers_pay_entries` | `WorkersPayRepository` | Register > Workers' pay |
| `bulk_orders`, `bulk_order_lines`, `bulk_order_takes`, `bulk_order_payments`, `bulk_order_cancels`, `faktur_cities`, `bulk_customers`, `bulk_customer_prices` | `BulkOrderRepository` | Faktur |
| `picklists`, `picklist_items`, `picklist_customers` | `PicklistRepository` | Warehouse |
| `salesman_*` | `SalesmanRepository`; rules in `pos_core` `salesman.dart` | Salesman; the Register reads its cash and waiting payments. Bought prices never reach a worker's device or browser. |
| `shop_profile` | `ShopProfileRepository` | Settings > Shop details, Settings > Banks |
| `audit_logs` | Every repository writes its own | Audit Logs |
| `settings` | `LocalDatabase` | On the device only |
| `sync_outbox` | The repositories fill it, `SyncOutboxRepository` empties it | Never in a backup |

Reports and Dashboard own no table: they read through `ReportingRepository`.

The server also has `api_requests`: the answer of a press, kept a day, so the
same press counts once.

## Rights

The owner may do everything. A worker has ticks.

- `kFeatures` (`lib/core/auth/features.dart`) is the list in the app,
  `kFeatureOrder` in `pos_contracts` what a device saves, `FEATURE_KEYS` in
  `pos-api/shared/authorization.ts` the server's. A right missing from one of
  them is lost when the owner presses Save, so `features_test.dart` and
  `router_test.ts` compare them.
- `ACTION_FEATURES` in the same file says which tick opens which action (any one
  of the listed is enough), `OWNER_ONLY` which actions no tick opens.
- The SQL functions check the same again. Only `service_role` may run them.

### Reads that come with a page

A page opened by one tick shows all of it, so these reads are also open to that
tick. Writes are not, and costs stay hidden without `cost_profit`.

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

### Costs and profit

`cost_profit` opens no page. It decides what is shown:

- `canSeeCosts` in the app, `Ctx.canSeeCosts` on the server, which takes cost and
  profit out of every answer for others. A bought price sent by others is
  ignored.
- The five `report_*` cost actions need `reports` **and** `cost_profit`
  (`COST_REPORTS`). On a device the same reads refuse an empty user.
- Limit: a device receives `avg_cost_mm` by sync whoever is signed in, so there
  the app only hides it.

## Shared parts of the app

| Part | Where |
| --- | --- |
| Colours, sizes, font | `core/theme/app_design.dart` |
| Buttons, bars, chips, phone rows | `core/theme/ui_kit/`; `phone_line.dart` is the phone's items table of POS, faktur, purchase and edit items |
| Periods, tiles, tables, charts | `core/theme/data_kit/` |
| Result windows and plain error texts | `core/feedback/`: no raw error is ever shown |
| History lists and previews | `core/history/` |
| ↻ | `core/shell/refresh.dart`, on every page another device can change. Pages that are typed into have none. |
| Printing | `core/printing/`: `print_document.dart` has the header, totals and footer, each template only its own sections. Prints show final prices; cost only for people who may see it. |
| Backup file, Drive | `pos_local_engine` `data_exporter.dart` / `data_importer.dart`, `core/backup/drive_backup.dart` |
| Settings (one page for app and web) | `features/settings/settings_screen.dart`; device-only cards in `features/settings/device_settings.dart`; backup from the browser in `features/settings/web_backup.dart` |

## Settings on the device

| Key | In a backup |
| --- | --- |
| `theme_mode`, `remember_login`, `demo_password_version`, `login_guard:*`, `profit_tracking_started_at` | Yes |
| `sync_cursor:*` | No, sync starts from the beginning after a restore |
| `license_code`, `activation_code`, `device_hw_uuid`, `device_install_uuid`, `auth_session`, `actor_grant:*`, `drive_backup` | No, by design: activate and sign in again |
