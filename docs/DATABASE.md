# Device database

SQLite, schema version **4** (4 added `action_requests`). The version is defined once:
`LocalDatabase.schemaVersion` in
`backend/dart/pos_local_engine/lib/src/database/local_database.dart`. Every
table, index and trigger is written once in `schema.dart` beside it, which is
the place to look for columns. The server's database is separate:
`backend/supabase/migrations/`.

The file is `wholesale_pos.db` in the app's support folder, with `device_id.txt`
next to it.

## Rules for the data

- **Money** is a whole number of cents (`1250` = 12.50 Br). Never a decimal.
- **Quantities** are thousandths of a unit (`2000` = 2). Stock is counted in the
  item's *smallest* unit. `products.unit` is the biggest unit and
  `pack_units_json` lists the smaller ones, each with how many fit in the one
  above. Prices are per biggest unit unless a smaller unit has its own.
- **Average cost** (`avg_cost_mm`) is per smallest unit times 1,000,000. Every
  purchase blends into it; every other stock change is stamped with it. Empty
  means unknown. The server's value wins.
- **Times** are ISO-8601 text in local time; the outbox sends them as UTC.
- **Ids** are made on the device, so nothing waits for the server.
- **Balances are worked out, not stored:** what a customer owes, what is left of
  a faktur, workers' pay and the drawer all come from their rows.
- **Append-only tables:** `sale_pickups`, `bulk_order_takes` and
  `bulk_order_payments` and `bulk_order_cancels` have triggers that refuse a change or a delete;
  `stock_movements`, `credit_repayments`, `salesman_adjustments` and
  `salesman_returns` are only ever added to by the code, and `salesman_payments`
  too, apart from the owner's answer (`status`) and undo (`undone_at`).
- **An undone give is a new row:** `sale_pickups` of kind `UNDO_PICKUP` takes
  its quantity off what was collected. `picklist_items.taken_qty` goes down and
  `undone_qty` up by the same amount (the server also keeps `give_ids`, the gives
  it already added); a Salesman sale keeps `give_undone_at` and
  `give_undone_by` and has no `given_at` again. Only the owner can do it.
- **Stock can not go below zero.** A trigger refuses it.
- Warehouse lines store requested and given quantities in the same scale.
  `qty_scale` is 1 for whole units and 1000 for thousandths. Existing lines
  retain scale 1 when the device is upgraded.
- `PRAGMA foreign_keys` is on for every connection.

## Tables

| Area | Tables | Good to know |
| --- | --- | --- |
| People | `users`, `devices`, `audit_logs` | A deleted worker with history keeps a row (`deleted_at`). |
| Shop | `settings`, `shop_profile`, `counters` | `shop_profile` has one row, `shop`: the printed header and the bank list (`banks`). |
| Items | `products`, `product_categories`, `product_images` | Up to five photos; `sort_order` 0 is the main one. |
| Stock | `stores`, `store_inventory`, `stock_operations`, `stocktake_lines`, `stock_movements`, `inventory_sync_conflicts`, `inventory_stock_adjustments` | `store_inventory.on_hand_milliunits` is the one truth. Each movement has a fixed id, so the same one can not count twice. Only stores with `pos_direct_deduction` are sold from. |
| Sales | `sales`, `sale_items`, `sale_payments`, `void_requests`, `sale_revisions`, `sale_payment_changes`, `sale_pickups` | `sale_payments` says how it was paid; the header only names the shape. `bank_name` here and on the faktur, salesman and pickup rows is a copy of the bank's name. A void is a status, never a delete. |
| Customers | `pos_customers`, `credit_repayments` | Fixed rows: `walk-in` (Berari) and `giveaway` (Home/Giveaway). They can not be renamed or deleted. |
| Register | `shifts`, `cash_movements`, `cash_movement_photos` | One open shift at a time. |
| Faktur | `bulk_orders`, `bulk_order_lines`, `bulk_order_takes`, `bulk_order_payments`, `bulk_order_cancels`, `bulk_customers`, `faktur_cities`, `bulk_customer_prices` | A faktur is called "bulk order" in the code. Its goods leave the stock when it is made. Its debt is not part of the customer's credit. `bulk_order_cancels` records cancelled lines for refund history. `bulk_customer_prices` is not used. `bulk_customers.discount_on` starts a new faktur at the discount prices. |
| Purchases | `direct_purchases`, `direct_purchase_lines`, `purchase_revisions`, `suppliers`, `purchase_orders`, `purchase_order_lines`, `purchase_receipts`, `purchase_receipt_lines` | No page makes suppliers or purchase orders. |
| Workers | `workers_pay_entries` | What workers earned and were paid. A faktur's rows are `wp:faktur:<line>:<n>`, written by `pos_faktur_workers_pay` and, offline, by the device; older ones are one per Give (`wp:load:<take>`). |
| Warehouse | `picklists`, `picklist_items`, `picklist_customers` | A sale makes its own list; ticking a line for later goods records the pickup. |
| Salesman | `salesman_items`, `salesman_item_costs`, `salesman_customers`, `salesman_sales`, `salesman_payments`, `salesman_returns`, `salesman_adjustments` | Apart from the shop's stock and reports; its cash goes into the drawer. A worker's payment is `PENDING` until the owner decides; `status` is empty on the owner's own, and the owner can undo one (`undone_at`). Goods that come back are `salesman_returns` rows; a cancel says how the money went back in `refund_*`. The bought price has its own table, so only an owner's device gets it. History (given and paid) is worked out, never stored. |
| Sync | `sync_outbox` | See [CLOUD_SYNC.md](CLOUD_SYNC.md). |

**Who changed it:** `pos_audit_logs` is not synced. A device writes its own rows
(`audit_changes.dart`); the server writes its own when the change arrives by sync
or from the web (`pos_log_product`, `pos_log_customer`, same words). They compare
the row before and after, so the same message twice logs once.

## Drawer money

One list of money moves makes every drawer number: the day list, the shift
summary, closing a shift and the check before workers' pay. On a device it is
`_movesSql` in `sqflite_shift_repository.dart`, on the server the view
`pos_drawer_moves`; both have the same kinds.

| Kind | Day | Money |
| --- | --- | --- |
| `SALE` | of the sale | what was paid, also when it is voided or items come back later |
| `VOID`, `RETURN` | the money went back | `sales.refund_*`, `sale_revisions.refund_*` |
| `CANCEL` | the money went back | ቀሪ እቃ, `sale_pickups` with a refund |
| `FAKTUR` | the money went back | `bulk_order_payments` of kind `REFUND` |
| `REPAID` | the loan was paid | `credit_repayments` |
| `SALESMAN` | the owner entered or approved it; out again on the day of an undo, a cancel or a return | cash of `salesman_payments` with a `shift_id`, `salesman_sales.refund_cash_minor_units`, `salesman_returns.cash_minor_units` |
| `DEPOSIT`, `OUT`, `WORKERS` | of the movement | `cash_movements` |

Expected cash = opening + the cash of all of them. The bank part of a refund is
counted beside it and never moves the drawer. A faktur payment is only a note
and is not in the list; its cash refund is. An edit (not a return) corrects the
sale on its own day.

A refund by cash and bank of one ቀሪ እቃ line is two rows: the goods are in the
first, the bank row has quantity 0. A `credit_repayments` row whose id starts
with `refund:` only charges the customer's account with money they got back (a
void of a repaid loan, returned goods that were on loan); the drawer skips it.

## Changing the schema

1. Change `schema.dart`, raise `schemaVersion`, and add a step for the new
   version in `_onUpgrade`. The whole upgrade is one transaction: it finishes or
   nothing changes.
2. `UPDATE_SCHEMA=1 flutter test test/core/database/schema_test.dart` writes
   the picture of the schema again. It is named after the version
   (`schema_v2.json`); point the test at the new name and keep the old ones, which
   `schema_upgrade_test.dart` starts from.
3. Make the demo data again (`docs/DEVELOPMENT.md`).

Before an upgrade the app writes a copy of the file next to it (`.bak`). A
database that is **newer** than the app is never touched: the app shows what to
do instead of opening it. The same page appears for a database made before
version 1.

### SQL that every Android can read

A phone uses the SQLite that came with it: 3.9 on Android 7, 3.22 on Android 10,
3.32 on Android 13. So the SQL uses no `ON CONFLICT ... DO UPDATE`,
`UPDATE ... FROM`, `RETURNING`, `DROP COLUMN`, window or json functions.
`old_android_sql_test.dart` looks for them. Android 7 also refuses `LOWER()` in
an index, so names use `COLLATE NOCASE`. CI runs the real database on Android
14; on Android 7 nobody tries it any more.

## Backup and restore

Settings > Export Data writes one JSON file with every business table, page by page
from a copy, so selling goes on meanwhile. Only an owner can.

Left out on purpose: password hashes, the license and activation code, device
ids, the sign-in, the Drive connection and sync grants. A backup file can
therefore not be used to copy a license to another machine.

**The web's file** (`"kind": "cloud"`) holds the rows of the server, read with
`backup_pull` of `pos-api` until a whole round over all tables brings nothing
new. Restore gives them to the sync code (`CloudSyncPuller`) in an empty
database, compares the counts, and then goes on with that database's own
export. `two_devices/run.sh` proves that the result equals a synced device.

Restore replaces everything in one transaction:

- It first writes a recovery copy of what is on the device.
- It takes a backup of this or an older schema version, and refuses a newer one
  or a file with a missing table. A photo that can not be read is skipped;
  anything else that is wrong stops the restore and nothing changes.
- It checks every foreign key before it commits.
- The outbox and the places where the sync stopped are cleared, so the device
  reads the shop again from the server.
- The owner who restores keeps their password. Everyone else needs a new one
  from the owner.

**After a restore** the app must be closed and opened again, the device must be
activated again and everybody signs in again. The app says so.

### Adding a list to a running shop

A restore clears the outbox, so what it brings never leaves that device.
Settings > Add items and customers
(`frontend/lib/features/settings/add_from_backup.dart`) reads the same file and
saves its items, stores, stock, customers and faktur cities through the normal
repositories instead. They go through the outbox to every device, nothing is
replaced, and the same file can be used again after it stopped half way.

### Every day to Google Drive

`frontend/lib/core/backup/drive_backup.dart` puts the same file, compressed, in
the owner's Google Drive: folder "Wholesale POS backups", file
`wholesale_pos_backup.json.gz`, updated once a day while an owner is signed in.
Every backup holds the whole shop, so there is one file and not one a day. After
a failure it tries again an hour later; after a week without a backup the owner
gets a message. To restore, download the file and pick it in Settings > Restore
Data. A restore forgets the connection, so connect Drive again.

What keeps a bad backup from replacing the only good one:

- Google swaps the content only when the whole new file has arrived.
- The id of the file is in the shop's database. A new, emptied or restored
  device does not have it and starts a second file with the same name, so an
  empty app never writes over the shop's backup.
- Google keeps the older versions for about 30 days: right click on the file in
  Google Drive, then **Manage versions**.

The app can see only the files it made itself. A build without a Google client
(`docs/DEVELOPMENT.md`) does not show the setting.
