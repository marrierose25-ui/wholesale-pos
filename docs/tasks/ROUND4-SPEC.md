# ROUND 4 — Spec (binding)

ROUND 4. You implement a fixed list of fixes and features in the wholesale POS. The architect already found every root cause and made every design decision. Your job is to implement exactly what is written. Do not redesign, do not "improve" other things, do not ask questions the spec answers. If something here is truly impossible, write it in the progress file, skip it, and continue.

Keep a progress file docs/tasks/ROUND4-PROGRESS.md: one line per item ID (done / partial + why / skipped + why). If you run out of time, the next agent continues from that file.

== 0. SAFETY RULES (binding) ==
- Production Supabase (project ref trcthxyyuapwavzeisvm) must not be touched. Never run supabase db push, functions deploy, link, or any --linked or --project-ref command.
- NEVER run frontend/test/integration/sync_matrix_live_test.dart.
- Never put a URL, key, password or activation code in code, tests, docs or logs.
- Do not commit, stage, push or deploy. Never git reset / clean / checkout / restore. The owner commits.
- Local SQLite schema changes only through _onUpgrade in local_database.dart (additive, guarded with PRAGMA table_info, atomic). schemaVersion becomes 51 (one definition). Update the version number in CLAUDE.md, .claude/rules/*.md and docs/DATABASE.md.
- Server schema changes go ONLY into ONE new file backend/supabase/migrations/20270121000000_round4.sql. Never edit 20270120 or older.
- Every business write and its outbox entry commit in the same SQLite transaction. Server authorization comes from the verified JWT only; never trust a customer_id from the request body.

== 1. SPEED RULES (binding: the owner wants this finished fast) ==
S1. This message is the spec. Do NOT read docs/, do NOT run graphify, do NOT sweep the disk or grep the whole repo "to understand". Open only the files named in an item, plus a file you must edit because the compiler tells you. Targeted greps for a string or symbol named in an item, inside the files or folders that item names, are allowed (and are how you find a line when the numbers below have shifted). Line numbers in this spec are from commit 168821f; if a line moved, find the quoted text near it.
S2. Do NOT run the full flutter test suite while working. After each item run only the test files you touched or created (flutter test <file>). Run `flutter analyze --fatal-infos` once per phase, not after every edit.
S3. Only at the very end, after the last phase compiles, run ONCE: flutter analyze --fatal-infos, flutter test (full), dart test in each backend/dart package you changed, deno check on pos-api/sync if you changed .ts, and backend/supabase/scripts/run_sql_suites.sh if you changed .sql. If a test fails, re-run only the failing files while fixing.
S4. Tests to write: only the ones listed under "Test" in each item. Keep them small (one file per item, real SQLite like the existing tests). Do not write widget golden tests. Do not add tests for pure UI moves.
S5. When an old test breaks because a screen moved or a widget was renamed, update its finder or navigation only. Never delete a scenario and never weaken a money/stock assertion. If an old test asserts behaviour this spec changes on purpose (listed per item), change the expected value and add a comment "Round 4: <item ID>".
S6. No refactors outside the items. No renames outside the items. No new packages.
S7. Progress lines short. Final report max 40 lines (format in section 9).
S8. Work in the phase order A, B, C, D, E, F, G, H, I, J. Each phase must compile before the next starts. Write ONE v51 upgrade step block (all v51 changes together, in this order: E2 finance drop, A8 repair, G1, H1, I1) and ONE server file 20270121_round4.sql whose sections are in this exact order, each starting with a banner comment `-- === ROUND4: <ID> <short name> ===`: A7 (pos_take_picklist_pickup_item), A10 (pos_report_profit_by_day, pos_report_item_profit), A11 (pos_sales_totals, pos_revenue_trend), B2 (pos_credit_customer_balances), E2 (finance removal; its step 3a copy of pos_sync_apply_inventory_base also receives the G1/H1/I1 sync branches), G1 (purchase_revisions, direct_purchases columns, pos_purchase_edit_core), H1 (workers_pay_entries table; direct_purchase_lines.workers_price_minor_units; copies of pos_apply_direct_purchase and pos_bulk_order_take_core with the ledger writes; pos_pay_workers; cash_movements.purpose itself is added in E2 step 5), H2 (register/shift functions incl. the A5 edits, pay_workers support), I1 (bulk_customers, bulk_customer_prices, pos_bulk_line_price, list/save/remove functions), I2 (drop check/uncheck, mark_paid_step, release, save_core), J1 (audit text in server functions, if any). Because E2's sync-apply copy calls functions created later in the file (pos_purchase_edit_core etc.), that is fine in plpgsql (resolved at run time). Within a section, order statements so the file applies top to bottom. Write a progress line after EACH item (not each phase). Also write ONE SQL test file backend/supabase/tests/round4_test.sql (add it to ci.yml and run_sql_suites.sh like the round3 test) covering: finance gone, purchase edit core (negative refused, replay no-op), workers pay ledger + payout, bulk customer list rule + forced cashier price, markPaidStep sets checked_at, picklist take writes sale_pickups.

== 2. GET THE CODE ==
Repo: C:\Users\www\wholesale_pos (Git Bash: /c/Users/www/wholesale_pos). git status must be clean on main at 168821f "Round 3: screens, finish and tests". If not clean, stop and ask the owner.

== 3. SHARED KIT (reuse; do not invent widgets) ==
frontend/lib/core/theme/ui_kit/ (barrel ui_kit.dart): AppTopBar, TopBarPill, MoreMenu/MoreMenuItem, AppPillBar/AppPillItem, AppSegmented, SearchBox, StatusChip/StatusTone, BusyButton, KitCard, KitCardTitle, KitLabel, KitTextField, KitSelect, SummaryRow, KpiLetterTile, KitDialog, confirmAction, EditorLayout, EditorBottomBar, LinesTable/LinesTableColumn, QtyStepper, formatMoney, formatQty.
frontend/lib/core/feedback/: showResult, friendlyError, runAction.
frontend/lib/core/history/: HistoryScreen, HistorySource, HistoryEntry, HistoryPreviewScaffold, HistoryTab, HistoryItemsTable.
Templates to copy layout from: features/customers/customers_screen.dart (list), features/credit/customer_credit_screen.dart (detail with tabs + history cards), features/sales/history/sale_history_source.dart (a HistorySource).
Wording rules (all new UI text): money "1,250.00 Br"; dates through core/utils/date_formatter.dart only; no explanatory subtitles under headers; errors through showResult(ok:false) with a plain sentence, never raw "Exception:".
User-facing text = anything rendered in the UI or matched by a test finder (find.text, find.byTooltip, semantic labels). NOT user-facing: code identifiers, enum values, DB strings, sync entity names, log/debug strings. When this spec lists exact strings, change exactly those.
Both shells: navigation lives twice, in frontend/lib/main.dart (native) AND frontend/lib/app_shell.dart (web). Every nav change in this spec must be done in BOTH.

==================================================================
PHASE A: CRASHES AND WRONG NUMBERS (bugs, verified)
==================================================================

A1. Reports crash on Expenses and Pickups tabs (LinesTable assert row.length == columns.length).
  File: frontend/lib/features/reports/reports_screen.dart.
  Cause: _sectionTable builds columns as ['Item', ...section.columns] and cells as [primary(+secondary), ...row.values]. Expenses passes columns ['By','Reason','Amount'] with values [reason, amount] (4 columns vs 3 cells). Pickups passes ['Receipt','Item','Waiting','Since'] with values [product, qty, days] (5 vs 4).
  Fix: give the section spec an optional `firstColumn` label (default 'Item'). _sectionTable uses it instead of the hard-coded 'Item'. Expenses: firstColumn 'Date', columns ['Reason','Amount'] (the user name stays as the grey second line under the date). Pickups: firstColumn 'Customer', primary = customer name, secondary = receipt number, columns ['Item','Waiting','Since']. Add `assert` nowhere new.
  Also in the Pickups tab: the chart shows "No sales in this period" because bars is const []. Replace the chart card with RankedBars "Waiting by customer" (value = lines waiting). Do not pass empty bars to BestDayBars anywhere; if a tab has no day data, hide that card.
  Test: test/features/reports/reports_round4_test.dart: pump Reports with one expense and one waiting pickup, open both tabs, expect no exception and the row texts.

A2. P&L chart crash on a loss day (BoxConstraints negative height).
  File: frontend/lib/features/dashboard/dashboard_screen.dart, class BestDayBars (~line 664). Bar height is (height-20)*value/max+2, negative for value < 0.
  Fix: compute maxAbs = max of |value| (min 1). Bar height = (height-20) * |value| / maxAbs + 2, clamped to >= 2. A negative value draws its bar in AppDesign.danger and its label with a leading "−". Add an optional `emptyText` parameter (default 'No data in this period'); Sales callers pass 'No sales in this period'.
  Test: add one case to the reports_round4_test: a profitByDay list with a negative day renders without exception.

A3. Totals wrap in the middle of the number ("1,185,000." / "00 Br").
  File: frontend/lib/core/theme/ui_kit/form_kit.dart, SummaryRow (~line 423).
  Fix: the value Text gets softWrap: false, maxLines: 1, and is wrapped in FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerRight) inside the Flexible. The label stays Expanded and may wrap. No other change.

A4. Qty fields show "030" (leading zero kept).
  File: form_kit.dart, QtyStepper (~line 215).
  Fix: when the field gains focus, select all text (controller.selection = TextSelection(baseOffset: 0, extentOffset: text.length)). In onChanged, if the text matches ^0+\d, strip the leading zeros (keep "0." for decimals) and move the cursor to the end. Applies everywhere QtyStepper is used.

A5. Register "Drawer today" lines do not add up.
  Files: frontend/lib/features/register/register_screen.dart (_drawerCard ~485), backend/dart/pos_core/lib/src/modules/register/domain/entities/register_day.dart, backend/dart/pos_local_engine/lib/src/repositories/sqflite_shift_repository.dart (getRegisterDay ~503, listRegisterDays ~534, _drawerBalanceAt ~438), backend/dart/pos_cloud_engine/lib/src/repositories/register/cloud_shift_repository.dart (the RegisterDay mapping), frontend/lib/core/printing/templates/day_report_print.dart.
  Causes (all three verified on the owner's data):
   (a) signed() uses v.abs() and always prints "+", so a negative line shows as positive.
   (b) a void refund is stored in credit_repayments with id 'refund:<saleId>' and a NEGATIVE cash amount, so it hides inside "Credit repayments (cash)" (on 19 Dec: 500 repaid − 111,000 refund = −110,500 shown as "+110,500").
   (c) bulk-order cash payments are in drawerEnd (via _drawerBalanceAt) but not in any breakdown line.
  Existing RegisterDay fields (confirmed): day, drawerStart, cashSales, bankSales, creditRepaymentsCash, creditsIn, debitsOut, cashRefunds, cashPaymentChanges, drawerEnd, salesCount, creditsCount, debitsCount, voidedCount.
  Fix:
   - RegisterDay gets three new int fields: voidRefundsCash (positive = cash paid out for voids), bulkOrderCash (cash received on bulk orders), workersPaid (defined in H2; add it now with default 0 — its row stays hidden until H2 fills it). Add them to the constructor (default 0), fromMap AND toMap, == / hashCode / copyWith if present. cloud_shift_repository.dart maps them from the keys void_refunds_cash, bulk_order_cash, workers_paid, default 0 when a key is missing.
   - Local (getRegisterDay and listRegisterDays): creditRepaymentsCash = SUM(cash_minor_units) WHERE id NOT LIKE 'refund:%'; voidRefundsCash = −SUM(cash_minor_units) WHERE id LIKE 'refund:%'; bulkOrderCash = SUM over bulk_order_payments with method 'CASH' of (CASE WHEN kind = 'PAYMENT' THEN amount_minor_units ELSE −amount_minor_units END) — the FULL amount, items + workers part (owner rule, H2). _drawerBalanceAt switches its bulk cash expression from items_part_minor_units to amount_minor_units the same way.
   - Server: the changes to pos_register_day and pos_register_days are made ONCE, in the H2 section of 20270121 (H2 lists both the A5 and the H2 edits). Do not copy those functions at A5 time.
   - Rename the register words (Round 4 naming). Exact strings, nothing else (code identifiers, DB values DEPOSIT/WITHDRAWAL and the customer-debt word "Credit" stay):
       register_screen.dart:265   '+ Credit'               -> '+ Cash in'
       register_screen.dart:270   '− Debit'                -> '− Cash out'
       register_screen.dart:388   'Credits in'             -> 'Cash in'
       register_screen.dart:395   'Debits out'             -> 'Cash out'
       register_screen.dart:442   AppPillItem('Credits'    -> AppPillItem('Cash in'
       register_screen.dart:443   AppPillItem('Debits'     -> AppPillItem('Cash out'
       register_screen.dart:518-519  rebuilt by the rows below
       register_history_screen.dart:610  'Credits ${...}'  -> 'Cash in ${...}'
       register_history_screen.dart:611  'Debits ${...}'   -> 'Cash out ${...}'
       register_kit.dart:20   'Credit' : 'Debit'           -> 'Cash in' : 'Cash out'
       register_kit.dart:261  'New credit' : 'New debit'   -> 'Cash in' : 'Cash out'
       register_kit.dart:356  'Save credit' : 'Save debit' -> 'Save cash in' : 'Save cash out'
       register_kit.dart:367  'Credit saved' : 'Debit saved' -> 'Cash in saved' : 'Cash out saved'
       register_kit.dart:370-371 'Credit not saved' / 'Debit not saved' -> 'Cash in not saved' / 'Cash out not saved'
       register_kit.dart:526  'Credit (in)' : 'Debit (out)' -> 'Cash in' : 'Cash out'
       day_report_print.dart:117  heading: 'Credits'       -> heading: 'Cash in'
       day_report_print.dart:133  heading: 'Debits'        -> heading: 'Cash out'
       (day_report_print.dart:102 'Credit' = sales left on customer credit: KEEP.)
     Then update the test finders that look for these exact old strings (S5).
   - _drawerCard rows, in this order. Use a helper `String money(int v)` that prints "+" for v > 0, "−" for v < 0, nothing for 0, built from the SIGNED value (delete signed()):
       From yesterday              drawerStart (no sign)
       Cash sales                  money(cashSales)
       Credit repayments (cash)    money(creditRepaymentsCash)
       Bulk order payments (cash)  money(bulkOrderCash)            only if != 0
       Cash in                     money(creditsIn)
       Cash out                    money(−debitsOut)
       Workers' pay                money(−workersPaid)             only if != 0
       Refunds for voided sales    money(−voidRefundsCash)         only if != 0
       Pickup cash refunds         money(−cashRefunds)             only if != 0 (the old "Cash refunds")
       Cash changes from edits     money(cashPaymentChanges)       only if != 0
       ─────────
       In drawer                   drawerEnd, bold green
   - ONE-LINE CHECK (owner-approved): under "In drawer" one small grey line: "Start {drawerStart} + In {sumIn} − Out {sumOut} = {drawerEnd}" where sumIn = cashSales + creditRepaymentsCash + bulkOrderCash + creditsIn + max(cashPaymentChanges, 0) and sumOut = debitsOut + workersPaid + voidRefundsCash + cashRefunds + max(−cashPaymentChanges, 0). If drawerStart + sumIn − sumOut != drawerEnd, show it in red with " (does not match)". Put the same two-function code in one place (a static helper on RegisterDay: `int get sumIn`, `int get sumOut`, `bool get reconciles`) and use it in register_screen, the register history day view (register_history_screen) and day_report_print.dart (Drawer box: add the line under "End").
  Test: test/features/register/register_day_round4_test.dart (real SQLite): a cash sale, a cash repayment, a void of an earlier-day sale with cash refund, a bulk order cash payment (items 1000 + workers 200), one cash in, one cash out -> getRegisterDay fields exactly right (bulkOrderCash 1200) and reconciles == true.

A6. Register history days are wrong (15 Dec missing, sales on the wrong day).
  File: sqflite_shift_repository.dart listRegisterDays (6 SQL strings with date(datetime(x, '+3 hours'))).
  Cause: local rows store created_at as LOCAL time without zone ("2026-12-15T21:10:00"), so adding 3 hours moves evening rows to the next day (15 Dec 21:10 sales landed on 16 Dec).
  Fix: replace every date(datetime(col, '+3 hours')) in this file with
     CASE WHEN col LIKE '%Z' OR col LIKE '%+00:00' THEN date(datetime(col, '+3 hours')) ELSE substr(col, 1, 10) END
  (rows pulled from the cloud may carry a UTC suffix; local rows do not). Write it once as a Dart helper String _dayExpr(String col) and use it in all six places. Also add the bulkOrderCash per-day query (A5) so each day reconciles. Check getRegisterDay's day boundaries use local midnight (they do today; leave them).
  Test: in register_day_round4_test: a cash sale at local 21:10 on day D appears on day D, not D+1.

A7. Warehouse "Take" never records the pickup, so Pickups still shows the goods as waiting and they get handed over twice (happened on REC-20261219-0003/0004/0005).
  Files: backend/dart/pos_local_engine/lib/src/repositories/sqflite_picklist_repository.dart (updateItemQuantities ~114, toggleItemTaken ~413), backend/dart/pos_local_engine/lib/src/repositories/sqflite_pickup_repository.dart (_atWarehouseMilliunits ~79), backend/supabase/functions/pos-api/modules/warehouse/picklist_items.ts (updatePicklistItems line 223), 20270121.
  Cause: the warehouse screen calls updateItemQuantities, which only sets taken_qty; the sale_pickups PICKUP row (and the warehouse->counter transfer) is written only by toggleItemTaken. _atWarehouseMilliunits only counts lines with taken_qty = 0, so a taken line drops out of "at warehouse" and its qty shows as "waiting here" again.
  Local fix:
   - In toggleItemTaken, move the TRANSFER block (from `final stockStoreId = line['stock_store_id']` to the closing `await _posting.enqueueOperation(txn, operationId); }`) unchanged into a new private method `Future<void> _transferForTake(DatabaseExecutor txn, {required String itemId, required Map<String, Object?> line, required String saleItemId, required String pickupStoreId, required String createdBy, required int qtyMilli})`, and call it from toggleItemTaken where the block was.
   - Add `Future<void> _recordTakeDelta(DatabaseExecutor txn, {required String picklistId, required Map<String, Object?> itemRow, required int oldTaken, required int newTaken})`. It does nothing unless itemRow has sale_item_id, pickup_milliunits > 0, and the sale (sale_items.sale_id -> sales) has collect_later = 1. Then:
       pickupTotal = pickup_milliunits; requested = requested_qty;
       part(t) = t >= requested ? pickupTotal : pickupTotal * t ~/ requested;
       deltaMilli = part(newTaken) − part(oldTaken);
       deltaMilli > 0: insert a sale_pickups PICKUP row (quantity = deltaMilli, created_by = the picklist's created_by) + SyncOutbox.upsertRow exactly like toggleItemTaken does, then if pickup_store_id is set and != the sale line's stock_store_id call _transferForTake(qtyMilli: deltaMilli);
       deltaMilli < 0: throw Exception('This quantity was already given; record a cancellation in Pickups instead.').
   - updateItemQuantities: inside its transaction, for each item read the current row (taken_qty before the update) and call _recordTakeDelta(oldTaken: current, newTaken: item.takenQty) BEFORE the UPDATE.
   - toggleItemTaken: lines WITH pickup_milliunits > 0 now go through _recordTakeDelta(oldTaken: current taken_qty, newTaken: isTaken ? requested : 0) instead of the inline exact-pickup code. Lines without pickup_milliunits keep today's "waiting" path unchanged.
   - _atWarehouseMilliunits: replace the SQL with
       SELECT COALESCE(SUM(pi.pickup_milliunits - CASE WHEN pi.taken_qty >= pi.requested_qty THEN pi.pickup_milliunits ELSE pi.pickup_milliunits * pi.taken_qty / pi.requested_qty END), 0) AS qty
       FROM picklist_items pi JOIN picklists p ON p.id = pi.picklist_id
       WHERE pi.sale_item_id = ? AND pi.deleted_at IS NULL AND p.deleted_at IS NULL AND pi.pickup_milliunits > 0 AND pi.requested_qty > 0
     _releaseAtWarehouse stays as it is (untaken lines only).
  Server fix (web; native already syncs its sale_pickups rows):
   - pos-api updatePicklistItems (picklist_items.ts:223) does a plain UPDATE of taken_qty (~line 259). Change the loop: first SELECT the item's sale_item_id, pickup_milliunits, taken_qty; if sale_item_id and pickup_milliunits are both non-null, call db.rpc("pos_take_picklist_pickup_item", { p_customer: ctx.customerId, p_user: ctx.userId, p_picklist_id: picklistId, p_item_id: itemId, p_new_taken: taken }) and skip the plain UPDATE for that item; otherwise keep the plain UPDATE. On rpc error return rpcFailure(error.message).
   - pos-api ALSO has togglePicklistItem (picklist_items.ts:345), which calls pos_toggle_picklist_pickup_item (line ~382). Change that call to db.rpc("pos_take_picklist_pickup_item", { p_customer, p_user, p_picklist_id: picklistId, p_item_id: itemId, p_new_taken: isTaken ? Number(item.requested_qty) : 0 }) and keep the existing `res.handled !== false` handling (the new function returns {handled: true, status}). After this, nothing calls pos_toggle_picklist_pickup_item; leave it in the database (do not drop).
   - 20270121: new function public.pos_take_picklist_pickup_item(p_customer uuid, p_user text, p_picklist_id text, p_item_id text, p_new_taken integer) RETURNS jsonb, SECURITY DEFINER, SET search_path = ''. Build it by copying pos_toggle_picklist_pickup_item (20270117 lines 2145-2287) and changing only: the input is p_new_taken instead of p_is_taken; the quantity written to sale_pickups is the delta computed with the same part() rule as above (old = current taken_qty); a negative delta raises 'This quantity was already given; record a cancellation in Pickups instead.'; taken_qty is set to p_new_taken; the transfer uses the delta. REVOKE ALL FROM PUBLIC, anon, authenticated; GRANT EXECUTE TO service_role, postgres (same as the original).
  Test: test/core/collect_later/warehouse_take_round4_test.dart (real SQLite): warehouse-store collect-later sale of 60 with take-now 30 -> list line 30; updateItemQuantities taken 30 -> one sale_pickups PICKUP of 30; listWaiting shows 30 waiting, 0 at warehouse; a fresh case with partial takes 10 then 30 (of 30) writes PICKUP 10 then 20; lowering taken from 30 to 10 throws.

A8. Warehouse list amounts show the full sale line (umer sugar 50 showed 102,000.00 Br, the price of all 120).
  Files: sqflite_sale_repository.dart, the auto-picklist insert (~line 809: 'line_total_minor_units': item.lineTotalMinorUnits); backend/supabase/functions/pos-api/modules/sales/auto_picklist.ts line 197 (line_total_minor_units: cap(line.line_total_minor_units)). No SQL change (the server auto picklist is built in this .ts file).
  Fix (local): when line.pickupMilliunits != null and lineOut = CollectLaterMath.lineOutMilliunits(billingQuantityMilliunits: item billing qty, unitFactorMilliunits: item unit factor) > 0, write CostMath.scaleByRatio(item.lineTotalMinorUnits, line.pickupMilliunits!, lineOut); otherwise keep the full total.
  Fix (web, auto_picklist.ts): when collectLater is true, line_total_minor_units = cap(Math.round(Number(line.line_total_minor_units) * qtyMilli / Number(line.billing_quantity_milliunits))) (guard billing qty 0 -> keep full).
  Data repair (v51 step, local only): UPDATE picklist_items SET line_total_minor_units = CAST(ROUND(si.line_total_minor_units * picklist_items.pickup_milliunits * 1.0 / (si.billing_quantity_milliunits * si.unit_factor_milliunits / 1000.0)) AS INTEGER) FROM sale_items si WHERE si.id = picklist_items.sale_item_id AND picklist_items.pickup_milliunits > 0 AND si.billing_quantity_milliunits > 0 AND si.unit_factor_milliunits > 0. (SQLite >= 3.33 supports UPDATE … FROM; if the analyzer/tests run an older SQLite, use a correlated subquery instead.) Enqueue nothing for the repair.
  Test: one case in warehouse_take_round4_test: list line total = 30/60 of the sale line total.

A9. Bulk-order report shows "Customer" for every row; its unpaid KPI excludes workers' price.
  File: backend/dart/pos_local_engine/lib/src/repositories/sqflite_bulk_order_repository.dart report() (~1122): LEFT JOIN pos_customers c ON c.id = b.customer_id and select c.name AS customer_name, like list() does (~244). Unpaid = itemsBalance + workersBalance (same as the bulk list and the customer page after B3).

A10. Item detail P&L: the per-day bars show the whole shop, and the qty tile is "—" unless the item is the shop's #1.
  Cause: item_detail_screen (~980) calls profitByDay without a product filter and itemProfit(limit: 1, sort: profit) for the whole shop.
  Files and exact changes:
   - backend/dart/pos_contracts/lib/src/repositories/reporting_repository.dart: add `String? productId` (named, optional) to profitByDay (line 34) and itemProfit (line 41).
   - sqflite_reporting_repository.dart: both queries get `AND si.product_id = ?` (and the bulk-order part `AND l.product_id = ?`) when productId != null.
   - pos_cloud_engine/lib/src/repositories/reporting/cloud_reporting_repository.dart: lines 135 and 155 add 'product_id': productId to the call payload when not null.
   - backend/supabase/functions/pos-api/modules/reporting/profit.ts: profitByDay and itemProfit pass p_product_id: body.product_id ?? null.
   - 20270121: the two server functions have no product parameter today (defined only in 20270115000000_reporting_pnl.sql). DROP FUNCTION public.pos_report_profit_by_day(uuid, text, timestamp with time zone, timestamp with time zone); DROP FUNCTION public.pos_report_item_profit(uuid, text, timestamp with time zone, timestamp with time zone, integer, text); then copy their bodies from 20270115 (lines 361-452 and 467-551), add a last parameter `p_product_id text DEFAULT NULL`, and pass p_product_id as the extra last argument to every inner call of public.pos_report_sale_revenue_lines(...) (lines 390 and 496) and public.pos_report_stock_loss_totals(...) (line 409). Re-issue the REVOKE/GRANT pairs with the new signatures (…, integer, text, text) and (…, timestamp with time zone, text).
   - item_detail_screen.dart: pass productId: _product.id to profitByDay and to itemProfit (keep limit: 1).
   - Test fakes that implement ReportingRepository (add the parameter to their overrides): frontend/test/app_shell_auth_gate_test.dart, frontend/test/features/dashboard/dashboard_redesign_test.dart, frontend/test/features/inventory/item_detail_price_test.dart, frontend/test/features/reports/reports_redesign_test.dart. If the analyzer names another file, add the parameter there too.

A11. Dashboard.
  - Remove the "Bulk orders unpaid" tile (owner request). In frontend/lib/features/dashboard/dashboard_screen.dart delete the tile (~436-460), _bulkFuture (79, 101, 295-296) and the constructor parameters bulkOrderRepository (49, 65) and onOpenBulkOrders (53, 67). In frontend/lib/main.dart delete the arguments bulkOrderRepository: (1274) and onOpenBulkOrders: (1285-1291) and the field _bulkOrdersTabRequest (1059) and the argument tabRequest: _bulkOrdersTabRequest (1456). Same in frontend/lib/app_shell.dart (695, 706-712, 328, 865). Remove the tabRequest parameter from BulkOrdersScreen (I3 rewrites that screen anyway).
  - Revenue rule (round-2 decision: revenue counts on the sale day INCLUDING credit):
     Local, sqflite_reporting_repository.dart: in getDashboardStats (revenueRow, ~line 75) and getRevenueTrend (~line 42) replace SUM($_collectedSql) with SUM(sales.total_minor_units) (keep the cash_revenue / bank_revenue figures as they are). In getRevenueTrend also drop `AND payment_method <> 'LOAN'`.
     Server, 20270121: copy public.pos_sales_totals (20261227000000_sale_payments.sql lines 1925-1980) and public.pos_revenue_trend (lines 1982-2014); in both, 'revenue' / total becomes sum(total_minor_units) for COMPLETED, non-demo sales (credit included; drop the payment_method IN ('CASH','BANK','MIXED') filter in pos_revenue_trend); add to pos_sales_totals the bulk-order revenue exactly like the local query (checked_at in range, items total = SUM(((quantity_milliunits − cancelled_milliunits) * unit_price_minor_units + 500) / 1000) over live lines) added into 'revenue', and its order count into the sales count, the same way getDashboardStats does. Keep the signatures (CREATE OR REPLACE) and re-issue the original REVOKE/GRANT lines (20261227 lines 2323-2326).
  - Top items: call itemProfit with sort: ItemProfitSort.revenue (the list shows revenue).
  Test: update dashboard_redesign_test expectations with comment "Round 4: A11".

A12. Inventory report shows quantities in the smallest unit (zeyt 515 instead of "128 carton + 3 fre") and cost per smallest unit.
  File: reports_screen.dart _loadInventory (~728): use item.product.formatStockBreakdown(qty) for every quantity in this tab (table, slow movers, ranked), and avg cost per BIGGEST unit: CostMath.priceForUnitMinor(avgCostMm, item.product.unitFactorMilliunitsAt(0)). Column header "Avg cost / {product.unit}" is not possible per row; use header "Avg cost (main unit)".

A13. Inventory list: red dot back for items at or below reorder level.
  File: frontend/lib/features/inventory/inventory_screen_new.dart (row builder near lines 810-870; commit 2e249cc removed the dot).
  Fix: an 8x8 circle before the item name: AppDesign.danger when status != StockStatus.healthy, nothing when healthy. Keep the amber stock text. Semantics label "Low stock".

A14. Bulk orders: status chip says "Paid" while another chip says "Part paid".
  Files: bulk_orders_screen.dart (~200-240), bulk_order_editor_screen.dart _stepChip (~980).
  Fix: for step == paid, the chip text depends on money: balance == 0 -> 'Paid'; paid > 0 and balance > 0 -> 'Part paid' (amber) and DROP the separate 'Part paid' chip; paid == 0 -> 'Payment due' (amber). "Remove release" is shown only when no line has any taken quantity (BulkOrderMath.taken == 0 for all lines) and status is not finished.

A15. Customers list "Number" column shows "New" for unsynced customers. File: backend/dart/pos_core/lib/src/modules/credit/domain/entities/pos_customer.dart line 33: `? 'New'` -> `? '—'` (and the doc comment on line 31). Cloud numbering stays as is.

==================================================================
PHASE B: MONEY CONSISTENCY
==================================================================

B1. Void refunds must not look like customer repayments.
  Files: features/credit/customer_credit_screen.dart (repayment cards ~237), sqflite_credit_repository.dart listRepayments.
  Fix: on the customer page, a credit_repayments row whose id starts with 'refund:' renders as "Refund for voided sale {receipt}" with a grey tone, not a green "Repayment". (The debt math already uses these rows correctly; do not change the math.)

B2. Workers' price is part of what a bulk customer owes.
  Local: sqflite_credit_repository.dart _bulkDebtSql (~59): debt from a checked, not cancelled bulk order = itemsTotal + workersTotal − SUM(payments) where payments use the FULL amount_minor_units (PAYMENT positive, other kinds negative) instead of items_part_minor_units. (Today only the items part: Credit showed 436,300 while the bulk list showed 440,680.)
  Server: copy public.pos_credit_customer_balances (latest definition: 20270118000000_bulk_orders.sql lines 2447-2536, with its REVOKE/GRANT at 2538-2541) into 20270121 and make the same change there (workers total added, amount_minor_units instead of items_part_minor_units).
  Owner rule behind it: the customer pays the workers' price like normal sale money (drawer or bank); the owner pays the workers later from the register (Phase H).

B3. One repayment settles the bulk order too (today the debt is tracked twice: the bulk screen still showed 88,000 after a repayment).
  Owner rule: an unpaid bulk balance IS the customer's credit debt; one repayment clears it everywhere.
  Design (no new tables, derived, identical on native and web):
  - New pure helper in backend/dart/pos_core/lib/src/modules/credit/credit_rounds.dart (same file as D2):
      Map<String,int> allocateCredit({required List<CreditDebt> debts, required List<CreditPayment> pooled})
    CreditDebt { String id; String kind ('SALE'|'BULK'); DateTime at /* document date: sale created_at, bulk checked_at */; int amount /* still owed after that document's OWN payments */ }.
    CreditPayment { DateTime at /* payment created_at */; int amount } = the customer's credit_repayments rows ('refund:' rows included; they are negative).
    Algorithm: sort debts by at, then id. P = sum of all pooled amounts (may be negative). Walk debts oldest first: take = P > 0 ? min(P, debt.amount) : 0; remaining[id] = debt.amount - take; P -= take. Return remaining. Oldest debt is paid first.
  - Debt amounts: SALE = the sale's credit (loan) remainder, as the credit repository already computes per sale for the customer page. BULK = BulkOrderMath.totals(order).itemsBalance + workersBalance (its own bulk_order_payments already subtracted) for orders with checked_at != null and not cancelled.
  - New frontend service frontend/lib/core/credit/customer_balances.dart: Future<Map<String,int>> remainingByDocument(String customerId) using CreditRepository (listRepayments(customerId), the customer's credit sales) and BulkOrderRepository (list() filtered by customerId). It works on both backends because both repositories exist on both.
  - Use the remaining amount as the order's displayed "Balance" / "Left to pay" in: bulk_orders_screen cards and the "Unpaid" filter, bulk_order_editor_screen totals and the Record payment default, the bulk print, the Reports bulk tab unpaid KPI (A9), and the customer page credit-sale/bulk cards ("left {x}"). When remaining is 0 the order shows "Paid" (the A14 rule uses remaining instead of balance).
  - The customer's total debt formula in sqflite_credit_repository (and server) does NOT change apart from B2; it already subtracts repayments once. Check: total debt == sum of remaining over all debts (assert in the test).
  - Recording a payment inside a bulk order keeps writing bulk_order_payments (unchanged). Recording a repayment on the customer page keeps writing credit_repayments (unchanged).
  Test: backend/dart/pos_core/test/credit_rounds_test.dart (add): sale debt 100 (day 1), bulk debt 200 (day 2), repayment 150 -> sale 0, bulk 150. And test/core/credit/bulk_debt_round4_test.dart (real SQLite): paid-step bulk order with 88,000 unpaid + repayment 88,000 -> customer debt 0 and remainingByDocument(order) == 0.

==================================================================
PHASE C: SELLING (POS)
==================================================================

C1. Default customer EMPTY, not Walk-in.
  File: frontend/lib/features/sales/new_sale_screen.dart (_preferredCustomer ~298 and the caller that sets _creditCustomer ??=).
  Fix: no customer is preselected. The customer picker shows the hint "Choose customer". Checkout (the Pay / Next button) is disabled with the reason "Choose a customer." until a customer is picked; Walk-in Customer stays in the list as a normal choice the cashier can pick. After a completed sale the form resets to no customer. Do not delete walkInCustomerId (other code uses it).

C2. Default store EMPTY.
  Same file, _loadStores (~332): remove `if (_store == null && stores.length == 1) _store = stores.first;`. The store selector shows "Choose store"; items cannot be searched/added until a store is chosen (show the reason "Choose a store first." in the search box hint). After a sale the store stays as chosen (only customer resets).

C3. The same item on separate lines in different units.
  Same file, _addProduct (~1103).
  Fix: picking a product NEVER changes an existing row. It always adds a new row. The new row's unit = the first unit index (0 = biggest) that no other row of the same product already uses; if all units are used, index 0. The cashier can still change the unit with the unit selector. _review already sums stock per product across rows (keep). Verified per line already (no change needed): sale save, collect-later take-now (per row), the auto picklist (one list line per sale line), sale edit (editSale consumes each old line of a product once, so two rows of one product each keep their own line), void, receipt print. The only code change is _addProduct.
  Test: test/features/sales/same_item_two_units_test.dart (real SQLite): sale with zeyt 2 carton + 3 fre as two rows -> two sale_items, stock reduced by the sum; edit the sale changing only the fre row -> carton row untouched.

C4. "How is it paid" starts at 0.00.
  Same file, _enterPaymentStep (~574): do not prefill _cashController with _grandTotal; leave cash and bank at '' with hint '0.00'. Add two small text buttons under the fields: "All cash" (cash = total, bank = 0) and "All bank" (bank = total, cash = 0). The remainder (credit) row keeps working; leaving money on credit still requires a saved customer (not Walk-in), unchanged.

C5. Warn when selling below cost (owner-approved suggestion).
  Same file, in the review step (where invalidReason is computed / before posting).
  Rule: for each line, costPerBilledUnit = CostMath.priceForUnitMinor(product.avgCostMm, row.unitFactorMilliunits) (skip if avgCostMm null). If unitPrice < costPerBilledUnit for any line, posting shows confirmAction(title: 'Price below cost', message: one line per item "{name}: price {price} is below cost" + (user can see costs ? " ({cost})" : ""), confirmLabel: 'Sell anyway'). Cancel returns to the form. Same check in bulk order save (bulk_order_editor_screen) for the owner. No block, only the confirm.
  Test: one case in same_item_two_units_test or its own small widget test: price below cost shows the dialog.

==================================================================
PHASE D: CUSTOMERS + CREDIT MERGE, CREDIT ROUNDS
==================================================================

D1. Merge Credit into Customers.
  Files: frontend/lib/main.dart (lines 1298-1312: the `entries.add(_ShellDestination('credit', …))` block), frontend/lib/app_shell.dart (lines 721-736: the same block; keep the `final credit = backend.credit; if (credit != null && user.can('pos'))` guard around the Customers entry), frontend/lib/features/credit/credit_screen.dart.
  Fix: delete the 'credit' destination blocks in both shells (nothing else navigates to 'credit'). The 'customers' destination stays, label "Customers"; CustomersScreen already has the pills "All" / "Owes money" (lines 215-216) and keeps its owesOnly parameter as the initial pill. Delete credit_screen.dart and its imports in main.dart and app_shell.dart. In frontend/test/features/screen_matrix_extra_test.dart line 415 replace the 'Credit' entry `CreditScreen(…)` with `CustomersScreen(…same repositories…, owesOnly: true)` under the key 'Customers owing'. Fix other tests that tapped a "Credit" sidebar item to tap "Customers" (S5). (The 'Credit' texts in reports_redesign_test, mixed_tender_label_test and history_screen_test are other screens: leave them.)

D2. Credit rounds: history is never lost.
  Files: features/credit/customer_credit_screen.dart; new pure helper backend/dart/pos_core/lib/src/modules/credit/credit_rounds.dart (export from the barrel).
  Rule: take the customer's timeline of debt events (credit sale remainder on the sale's date, checked bulk order debt on the checked date, voids/refunds as they affect debt) and payments (credit_repayments incl. 'refund:' rows) sorted by time. Walk it with a running balance. A round starts at the first event that makes the balance > 0 and closes at the event that brings it to <= 0. Events after a close start a new round from 0.
  API: List<CreditRound> buildCreditRounds(List<CreditEvent> events). CreditRound { DateTime start; DateTime? closedAt; int borrowed; int repaid; List<CreditEvent> events; bool get isOpen }.
  UI: the customer page header KPIs show only the OPEN round (owed now, borrowed this round, repaid this round). The segmented control gets a last tab "History": closed rounds newest first, each a history card "Round {n} · {start} – {closedAt}" with borrowed / repaid, tap -> the same cards as the current tabs filtered to that round. The existing All / Credit sales / Bulk orders / Repayments tabs show the open round only. A customer with balance 0 shows "Nothing owed" and the History tab.
  Test: backend/dart/pos_core/test/credit_rounds_test.dart: borrow 100, repay 100, borrow 50 -> 2 rounds, first closed, second open with borrowed 50.

==================================================================
PHASE E: REMOVALS AND MOVES
==================================================================

E1. Remove To take.
  Files: frontend/lib/features/bulk_orders/to_take_screen.dart (delete), main.dart (~1467), app_shell.dart (~877), core/auth/features.dart (keep the 'bulk_orders_take' FeatureDef: it now means "may give bulk orders in Warehouse", label "Give bulk orders"). Workers give bulk-order goods from the Warehouse screen (F1). Delete tests that only test ToTakeScreen and move their take scenarios into F1's test (S5: keep the scenarios).

E2. Remove Money tracking (finance) COMPLETELY: app, sync, local database and server, "as if the feature never existed" (owner decision). Credits replace it.
  App code, delete: frontend/lib/features/finance/ (whole folder); the 'finance' nav destination in main.dart (~1346) and app_shell.dart (~780); the 'finance' FeatureDef in core/auth/features.dart (and its Users permission tick); FinanceRepository wiring in core/backend/native_backend.dart and cloud_backend.dart; core/models/finance_category.dart and finance_entry.dart; every finance hook in features/sales/shift.dart, features/warehouse/warehouse_shared.dart, core/feedback/friendly_error.dart, core/models/picklist.dart, core/sync/actor_grant_store.dart.
  Packages, delete: pos_core finance.dart (+ barrel export + finance fields in the cash_movement/picklist entities); pos_contracts finance_repository.dart (+ barrel, the app_backend getter, the feature_gate entry, finance references in user_repository/sync_backend/sync_outbox_entry); pos_local_engine sqflite_finance_repository.dart (+ barrel) and the finance branches in sqflite_user_repository, sync_outbox, sync_pull_applier, data_exporter, data_importer; pos_cloud_engine: delete the folder lib/src/repositories/finance/ and the finance references in the barrel, cloud_picklist_repository, supabase_sync_backend, sync_gateway_backend. Delete the tests that only test finance. At the end of E2, `grep -rli financ frontend/lib backend/dart backend/supabase/functions` must return nothing.
  Local DB (v51 step): DELETE FROM sync_outbox WHERE entity_type LIKE 'finance%'; DROP INDEX IF EXISTS finance_entries_category_id; DROP INDEX IF EXISTS finance_entries_status; DROP INDEX IF EXISTS finance_entries_entry_date; DROP TABLE IF EXISTS finance_entries; DROP TABLE IF EXISTS finance_categories; UPDATE cash_movements SET source_finance_entry_id = NULL; then, only if SELECT sqlite_version() is >= 3.35.0, ALTER TABLE cash_movements DROP COLUMN source_finance_entry_id (verified: no local index or trigger uses this column). On older SQLite (some Android phones) leave the nulled column and never reference it. Remove the finance tables and that column from the fresh-install CREATE path so new installs never have them. Old JSON backups: DataImporter silently ignores finance keys.
  Server (20270121), exact list — do it in this order inside section "E2" of the file:
   1. TypeScript: delete the folder backend/supabase/functions/pos-api/modules/finance/; in pos-api/index.ts delete the import at line 61 and the 14 finance_* routes at lines 183-197; in pos-api/shared/auth.ts delete "finance" from the feature list (line 33) and the 14 finance_* entries (lines 77-90); in pos-api/shared/authorization.ts delete "finance" (line 9) and the 14 finance_* entries (lines 163-176); in pos-api/modules/users/user_actions.ts delete the two pos_finance_entries counters (lines 354-355); in pos-api/tests/mock_db.ts, router_test.ts and architecture_test.ts delete the finance mocks/cases; in sync/index.ts delete the finance_categories/finance_entries pull tables (lines 202-209), the four finance aliases (247-250) and the two entity names (311-312).
   2. Data: DELETE FROM public.sync_mirror WHERE entity_type IN ('finance_category', 'finance_entry'); DELETE FROM public.pos_audit_logs WHERE action LIKE 'FINANCE%'; UPDATE public.pos_users SET permissions = permissions - 'finance' WHERE permissions ? 'finance'; UPDATE public.actor_grants SET permissions = permissions - 'finance' WHERE permissions ? 'finance';
   3. Recreate (CREATE OR REPLACE, copy body, apply the listed edits, keep grants as in the source):
      a) public.pos_sync_apply_inventory_base(uuid, integer, text): copy 20270120000000_round3.sql lines 2341-4180 (function + its REVOKE/GRANT). Edits by ORIGINAL line number: delete line 2439 (WHEN 'finance_category') and line 2452 (WHEN 'finance_entry'); lines 2507-2510 become `IF upper(rec.operation) = 'DELETE' THEN RAISE EXCEPTION 'A device cannot delete a cloud record.'; END IF;`; in lines 2514-2516 remove `, 'finance_entry'` from the IN list; line 2923 `NULLIF(mv->>'source_finance_entry_id', ''));` becomes `NULLIF(mv->>'purpose', ''));` (H1 purpose column); delete lines 3192-3411 (the whole `ELSIF rec.entity_type = 'finance_category'` and `ELSIF rec.entity_type = 'finance_entry'` branches, up to but not including line 3412 `ELSIF rec.entity_type = 'picklist'`). Leave the DECLARE block as is. The other Round 4 sync branches (purchase_edit, workers_pay_entry, bulk_customer, bulk_customer_price) are added to this SAME copy, before the `ELSIF rec.entity_type = 'picklist'` branch, with ORDER BY priorities: bulk_customer 4, bulk_customer_price 5, purchase_edit 7, workers_pay_entry 11.
      b) public.pos_add_cash_movement and public.pos_add_cash_movement_unchecked: the last parameter p_source_finance_entry_id is replaced by p_purpose. Postgres cannot rename a parameter in place, so: DROP FUNCTION public.pos_add_cash_movement(uuid, text, text, text, bigint, text, text, text, text); DROP FUNCTION public.pos_add_cash_movement_unchecked(uuid, text, text, text, bigint, text, text, text, text); then CREATE both with the same 9 parameter types, last one named p_purpose text DEFAULT NULL::text.
         pos_add_cash_movement = copy of 20261201000000_actor_authorization.sql lines 448-470 with p_source_finance_entry_id renamed to p_purpose; grants exactly as lines 606-617.
         pos_add_cash_movement_unchecked = copy of 20261207000000_request3_reason_drift_audited_link.sql lines 33-212 with these edits: delete the DECLARE variables v_source, v_entry_candidates, v_entry_weak, v_late, v_late_weak, v_drift; delete the three legacy blocks (from the comment "-- A pre-20261204 till wrote the reversal" through the end of the REASON DRIFT `END IF;`) and the "-- The same LEG of the same collection" block; validate `IF p_purpose IS NOT NULL AND p_purpose NOT IN ('WORKERS_PAY') THEN RAISE EXCEPTION 'Invalid movement purpose.'; END IF;`; the INSERT column list ends with `purpose` instead of source_finance_entry_id and VALUES ends with `NULLIF(btrim(COALESCE(p_purpose, '')), '')`; the `IF NOT inserted` lookup becomes just `WHERE customer_id = p_customer AND id = mv_id`. Grants as in the source file (line 362 onward).
         pos-api register/shift_actions.ts (line 172) needs no change (it never passed the last argument).
      c) public.pos_purge_demo_ledger() and public.pos_demo_ledger_report(): copy from 20261030000000_production_baseline.sql (lines 1226-1336 and 881-939, plus their grants right after) and delete the three-line `AND (m.source_finance_entry_id IS NULL OR EXISTS (... pos_finance_entries ...))` condition in each (lines 1286-1289 and 926-929).
   4. DROP FUNCTION IF EXISTS (exact signatures):
        public.pos_complete_finance(uuid, text, text), public.pos_complete_finance_unchecked(uuid, text, text),
        public.pos_delete_finance_category(uuid, text, text), public.pos_delete_finance_entry(uuid, text, text), public.pos_delete_finance_entry_unchecked(uuid, text, text),
        public.pos_finance_person_totals(uuid, text),
        public.pos_legacy_linked_reversal_candidates(uuid, bigint, text, text), public.pos_legacy_linked_reversal_candidates_weak(uuid, bigint, text),
        public.pos_legacy_reversal_candidates(uuid, text, text), public.pos_legacy_reversal_entry_candidates(uuid, bigint, text, text), public.pos_legacy_reversal_entry_candidates_weak(uuid, bigint, text),
        public.pos_link_legacy_reversal(uuid, text, text, text, text), public.pos_mark_movement_unrelated(uuid, text, text, text, text), public.pos_revoke_unrelated_verdict(uuid, text, text, text, text),
        public.pos_legacy_actor_ok(text, text, text, text).
   5. Tables/indexes/columns: DROP TABLE IF EXISTS public.cash_movement_reconciliations; DROP INDEX IF EXISTS public.cash_movements_one_per_finance_leg; DROP INDEX IF EXISTS public.cash_movements_one_per_finance_entry; ALTER TABLE public.cash_movements DROP COLUMN IF EXISTS source_finance_entry_id; ALTER TABLE public.cash_movements ADD COLUMN IF NOT EXISTS purpose text CHECK (purpose IS NULL OR purpose IN ('WORKERS_PAY')); DROP TABLE IF EXISTS public.pos_finance_entries; DROP TABLE IF EXISTS public.pos_finance_categories; DROP TABLE IF EXISTS public.finance_entries; DROP TABLE IF EXISTS public.finance_categories; (no CASCADE: if a DROP fails, a dependent object is missing from the lists above — add it to step 3 or 4 and note it in the report.)
   6. SQL test suites (backend/supabase/tests/):
      - Delete the folder request3_financial_integrity/ and its two CI steps in .github/workflows/ci.yml (the step named "Request 3 financial integrity SQL tests", line ~221-227, and the concurrency step at ~line 236 with its name line). run_sql_suites.sh reads ci.yml, so nothing else.
      - request3_actor_authorization/request3_actor_authorization_test.sql: delete lines 137-138 (DELETE FROM pos_finance_*); remove the "finance", element from the JSON arrays on lines 168, 174, 176 and 405; delete section A6 (lines 507-560, from its "-- ===… A6" header to the line before the next header).
      - request3_acceptance/request3_acceptance_test.sql: delete lines 88-89 (DELETE FROM pos_finance_*); remove "finance" from the JSON arrays on lines 113, 115, 119; in B3 replace the finance_category refusal (lines 222-239) by the same check with entity 'stock_operation' (payload key 'stock_operation', value jsonb_build_object('kind','ADJUSTMENT','status','POSTED','store_id','s-none','created_at', now())) — cashNoFin has no 'inventory' tick, so it must land REJECTED and not RETRYABLE; rename the comment accordingly; delete sections B4 (241-299), B5 (300-372), B7 (418-530) and B8 (531-593).
      - inventory_foundation_test.sql line 4: only a comment; change "AFTER request3_financial_integrity" to "AFTER request3_acceptance".
      - round4_test.sql asserts: SELECT count(*) = 0 FROM pg_class WHERE relname ILIKE '%financ%' AND relnamespace = 'public'::regnamespace; same for pg_attribute (attname ILIKE '%financ%' on public tables, not dropped); same for pg_proc (proname ILIKE '%financ%' OR prosrc ILIKE '%financ%') in schema public.
  Test: test/core/database/finance_removed_test.dart: upgrade a v50 database that has finance rows and pending finance outbox rows -> tables gone, outbox rows gone, cash_movements still readable; importing an old backup with finance keys succeeds.
  Write in the final report, in capitals: "APPLYING 20270121 DELETES ALL MONEY TRACKING DATA ON THE SERVER IT RUNS ON."

E3. Users and Audit log move into Settings.
  Files: main.dart (~1496-1503), app_shell.dart (~906-910), features/settings/settings_screen.dart.
  Fix: remove the 'users' and 'audit' nav destinations from both shells. In Settings add a card "People and records" (use _sectionCard) with two rows: "Users" (visible if user.can('users')) and "Audit log" (visible if user.can('audit')). Each pushes the existing screen (UserManagementScreen(userRepository: backend.users, currentUser), AuditLogScreen(saleRepository: backend.sales, currentUser)) with a back button (AppTopBar showBack: true). The feature keys and permission ticks stay.

==================================================================
PHASE F: WAREHOUSE "GIVE" AND PICKUPS
==================================================================

F1. Warehouse screen redesign: "Give", not "Take". (The owner left this design to the architect; it is final.)
  Files: frontend/lib/features/warehouse/warehouse_screen.dart, picklist_detail_screen.dart, warehouse_history_screen.dart, frontend/lib/core/take/take_widgets.dart (used only by these two warehouse files and the bulk editor after E1).
  - Exact text changes (code identifiers stay; only these strings):
       warehouse_screen.dart:170        'Take ${item.productName}'          -> 'Give ${item.productName}'
       warehouse_screen.dart:187        successTitle: 'Taken'               -> 'Given'
       warehouse_screen.dart:190        failTitle: 'Not taken'              -> 'Not given'
       warehouse_screen.dart:206-207    '... not taken yet. ' 'They will be marked as taken.' -> '... not given yet. ' 'They will be marked as given.'
       warehouse_screen.dart:407        'Partly taken'                      -> 'Partly given'
       picklist_detail_screen.dart:94   'Take ${item.productName}'          -> 'Give ${item.productName}'
       picklist_detail_screen.dart:111  'Taken'                             -> 'Given'
       picklist_detail_screen.dart:114  'Not taken'                         -> 'Not given'
       picklist_detail_screen.dart:253  'Partly taken'                      -> 'Partly given'
       picklist_detail_screen.dart:267  'Items taken'                       -> 'Items given'
       picklist_detail_screen.dart:286  'Take…'                             -> 'Give…'
       picklist_detail_screen.dart:311  LinesTableColumn('Taken'            -> LinesTableColumn('Given'
       picklist_detail_screen.dart:353  'taken'                             -> 'given'
       warehouse_history_screen.dart:46 'Partly taken'                      -> 'Partly given'
       warehouse_history_screen.dart:83 'Partly taken'                      -> 'Partly given'
       take_widgets.dart:172            '... left'                          -> '... left to give'
       take_widgets.dart:214            'Take'                              -> 'Give'
       take_widgets.dart:238            confirmLabel = 'Confirm take'       -> confirmLabel = 'Give'
     Update test finders that use these exact old strings (S5).
  - Layout: AppTopBar "Warehouse", pills "To give (n)" / "Given today". To give = a list of history-style cards (HistoryEntry look): customer name + phone, doc no (receipt number, or the bulk order number), date, first 2 lines "item · left qty", green "n items left". Tap -> detail: header card (customer, receipt/order no, store, date), LinesTable Item | Ordered | Given | Left | [Give], where Give opens the existing quantity sheet starting at 0 (QtyStepper, max = left). 3-dot on the detail: Give all, Print list, Delete list (owner / warehouse tick, as today).
  - Released bulk orders with untaken lines appear in the same To give list (StatusChip "Bulk order", purple). Their Give button calls the existing BulkOrderRepository.take(...) (the method To take used). Only the owner or users with bulk_orders_take can give bulk lines; for others the card shows but Give is disabled.
  - The sidebar Warehouse entry shows a count badge = number of To give cards. The Warehouse nav entry is shown when the user has the warehouse tick, the warehouse-fill tick OR bulk_orders_take (both shells), so workers who only load bulk orders still see it.
  Test: test/features/warehouse/warehouse_give_round4_test.dart: a picklist card and a released bulk order appear; Give 10 updates "left".

F2. Pickups as a history list.
  File: frontend/lib/features/pickups/pickups_screen.dart (1075 lines, today a master-detail).
  Fix: replace the master-detail with: AppTopBar "Pickups", SearchBox, pills "Waiting (n)" / "Done"; a list of history cards (customer + phone, receipt no on the right, sale date, first 2 waiting lines "item · qty waiting", amber "n items waiting"). Tap -> a detail screen (push, AppTopBar with back) containing what the right pane shows today: lines with steppers starting at 0, the history card, and the actions (F3). "Done" pill lists sales with nothing waiting in the last 30 days (read-only detail with history).

F3. Pickups default action by store type.
  Files: pickups_screen.dart (detail actions ~820-980), pos_contracts pickup_repository.dart WaitingPickupOrder, sqflite_pickup_repository.dart listWaiting, cloud pickup repository + pos-api pickups list.
  - Add to WaitingPickupOrder: `final String? saleStoreId; final bool saleFromWarehouseStore;` (true when the sale's stock store has auto_picklist = 1). Fill it locally (join stores) and in the cloud list (server joins stores.auto_picklist).
  - Detail bottom button: if saleFromWarehouseStore -> primary "Send to warehouse" (opens the existing send dialog, store preselected to the sale's store) and "Hand over now" moves into the 3-dot menu. Else -> primary "Hand over" (today's behaviour) and "Send to warehouse…" stays in the 3-dot menu. Cancel / Swap stay in the 3-dot menu.

==================================================================
PHASE G: PURCHASE EDIT
==================================================================

G1. Edit a purchase that was entered wrong.
  Owner rules: an edit that would make stock negative is BLOCKED; add hardening so data can never be corrupted (see "Hardening" below).
  Pattern: copy the Round 3 sale-edit design (sale_revisions, SALE_EDIT stock operation, entity 'sale_edit', "Edited" tag, old version viewable). Files: backend/dart/pos_contracts/lib/src/repositories/direct_purchase_repository.dart, backend/dart/pos_local_engine/lib/src/repositories/sqflite_direct_purchase_repository.dart, backend/dart/pos_cloud_engine/lib/src/repositories/procurement/cloud_direct_purchase_repository.dart, backend/dart/pos_local_engine/lib/src/sync/sync_pull_applier.dart (~3008), frontend purchased_screen.dart (preview 3-dot), purchasing/new_purchase_screen.dart (reuse as the editor with an `editing` purchase).
  Local schema v51: CREATE TABLE purchase_revisions (id TEXT PRIMARY KEY, purchase_id TEXT NOT NULL, revision_no INTEGER NOT NULL, old_lines_json TEXT NOT NULL, new_lines_json TEXT NOT NULL, old_store_id TEXT, new_store_id TEXT, edited_by TEXT NOT NULL, created_at TEXT NOT NULL); ALTER TABLE direct_purchases ADD edited_at TEXT, ADD edit_count INTEGER NOT NULL DEFAULT 0.
  New method: Future<DirectPurchase> editPurchase({required String purchaseId, required List<DirectPurchaseLineInput> lines, String? storeId, String? notes, required String userId}). Permission: exactly the same check createPurchase uses today (reuse it). In ONE transaction:
   1. Load old lines. Compute per product the delta in smallest-unit milliunits (new − old) for the same store (if the store changed: −old at old store, +new at new store).
   2. If any delta is negative and the store's on-hand would go below 0: throw Exception('{name}: only {onHand} left in {store}; this edit would make stock negative.').
   3. Insert ONE stock_operations row kind 'ADJUSTMENT', status 'POSTED', source_kind 'PURCHASE_EDIT', source_id = revision id, notes 'Purchase edit {purchase ref}', and apply each non-zero delta with _posting.applyBalanceDelta: kind 'ADJUSTMENT_IN' for a positive delta, 'ADJUSTMENT_OUT' for a negative one (the same kinds the sale edit uses). 'PURCHASE_EDIT' is NOT a cost-bearing source kind, so the posting must not recompute the average by itself.
   4. Average cost (explicit, after the deltas): for each touched product, with A = products.avg_cost_mm before the edit (null -> skip the product), H = total on-hand of the product in ALL stores before the edit (smallest-unit milliunits), oldQ/oldC = the old lines' qty (smallest-unit milli) and per-smallest-unit cost (mm) for that product, newQ/newC the same for the new lines, H2 = H − oldQ + newQ:
        if H2 > 0: newAvg = round_half_up((A*H − oldC*oldQ + newC*newQ) / H2) using BigInt (CostMath style); if newAvg <= 0 keep A.
        else keep A.
      UPDATE products SET avg_cost_mm = newAvg; stamp the edit's stock_movements.unit_cost_mm with newC for ADJUSTMENT_IN rows and A for ADJUSTMENT_OUT rows.
   5. Replace the lines: DELETE FROM direct_purchase_lines WHERE purchase_id = ?; INSERT the new lines with NEW ids generated on the device. Verified: no table has a foreign key to direct_purchase_lines.id (only purchase_id is used), so delete-and-reinsert is safe. The new line ids travel in the outbox payload; the server must use exactly those ids.
      Pull side: sync_pull_applier.dart inserts pulled lines with INSERT OR IGNORE (~line 3013). Change the direct_purchases pull so that when a pulled header's edit_count is greater than the local edit_count, it first DELETEs the local lines of that purchase, then inserts the pulled lines, and updates edited_at/edit_count on the header.
   6. Insert purchase_revisions, set edited_at/edit_count, enqueue 'purchase_edit' outbox entity (payload: purchase id, revision, new lines, store) in the same transaction.
  Server (20270121):
   - Table public.purchase_revisions: copy the sale_revisions table block from 20270120000000_round3.sql lines 29-60 (columns, PK (customer_id, id), FK to customers, RLS enable, index, touch_received_at trigger, GRANT lines) and adapt: purchase_id text NOT NULL with FK (customer_id, purchase_id) REFERENCES public.direct_purchases(customer_id, id) ON DELETE CASCADE (direct_purchases has PRIMARY KEY (customer_id, id)), kind column dropped, before_json/after_json kept, UNIQUE (customer_id, purchase_id, revision_no).
   - ALTER TABLE public.direct_purchases ADD COLUMN IF NOT EXISTS edited_at timestamptz, ADD COLUMN IF NOT EXISTS edit_count integer NOT NULL DEFAULT 0; ALTER TABLE public.direct_purchase_lines ADD COLUMN IF NOT EXISTS workers_price_minor_units bigint (H1).
   - Function public.pos_purchase_edit_core(p_customer uuid, p_user text, p_payload jsonb) RETURNS jsonb, SECURITY DEFINER, SET search_path = ''. Payload = the device outbox payload {revision_id, purchase_id, revision_no, store_id, notes, lines:[{id, product_id, unit, unit_factor_milliunits, quantity_milliunits, unit_cost_minor_units, workers_price_minor_units}]}. Steps = the local steps 1-6 + H-a..H-f: require feature 'inventory' (public.pos_require_feature; owners pass); SELECT … FOR UPDATE the purchase; replay check on purchase_revisions id; revision_no = edit_count + 1; build the movements JSON and call public.pos_apply_stock_operation(p_customer, v_revision_id, jsonb_build_object('stock_operation', jsonb_build_object('kind','ADJUSTMENT','status','POSTED','store_id',…,'source_kind','PURCHASE_EDIT','source_id',v_revision_id,'created_by',p_user,'created_at',now(),'posted_at',now()), 'stocktake_lines','[]'::jsonb, 'stock_movements', v_movements), p_user) — the same call shape as pos_sale_edit_apply_core (20270120 lines ~620-640); then set public.pos_products.avg_cost_mm with the step-4 formula; replace public.direct_purchase_lines (delete + insert with the payload ids); insert the revision; update edited_at/edit_count; insert the workers' pay PURCHASE_EDIT entry (H1); audit 'PURCHASE_EDITED'. REVOKE ALL FROM PUBLIC, anon, authenticated; GRANT EXECUTE TO service_role, postgres.
   - Sync: a 'purchase_edit' branch in the pos_sync_apply_inventory_base copy (E2 step 3a): `PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory'); PERFORM public.pos_purchase_edit_core(p_customer, v_actor_id, rec.payload);` (the server gates direct purchases on 'inventory', see the direct_purchase branch at 20270120 line 4072). Add 'purchase_edit' to the sync/index.ts entity name list next to 'sale_edit'.
   - pos-api: new action edit_purchase in backend/supabase/functions/pos-api/modules/procurement/procurement_actions.ts calling the core with the body as payload; register it in index.ts and in shared/authorization.ts with feature ["inventory"].
  Everything linked updates automatically because it reads purchases/stock/avg: purchased history, item detail purchase list, stock, reports Purchases, P&L cost of later sales, and the workers' pill (H1: purchase labour is recomputed from the edited lines).
  UI: Purchased preview 3-dot -> "Edit purchase" opens NewPurchaseScreen in edit mode (title "Edit purchase", save button "Save changes", lines prefilled). The card and preview show StatusChip "Edited" (grey) and the preview gets a tab "Changes" listing revisions (date, user, old -> new per line).
  Hardening (all required):
   H-a Stale edit guard: editPurchase takes `required int expectedEditCount`; if direct_purchases.edit_count != expectedEditCount, throw Exception('This purchase was changed on another device. Close it and open it again.'). The server core checks the same (revision_no must equal edit_count + 1), locks the purchase row with SELECT ... FOR UPDATE, then the touched store_inventory rows ordered by product id (no deadlocks).
   H-b Idempotent replay: the revision id is generated on the device and travels in the outbox payload; the server inserts purchase_revisions with ON CONFLICT (id) DO NOTHING and returns early when the revision already exists, so a retried sync never applies an edit twice.
   H-c Input checks (device AND server): every line qty > 0, unit cost >= 0, product exists and is not deleted, unit factor recomputed from the product's unit chain at edit time (never trusted from the client), at least one line, store exists and is active. A purchase still in the pending-recovery state cannot be edited.
   H-d One transaction: stock deltas, avg cost, lines, revision, the workers' pay adjustment (H1) and the outbox entry commit together or not at all.
   H-e Self-check: inside the same transaction, after applying, for each touched product+store compare the store_inventory on-hand with SUM(stock_movements) for that product+store; if they differ, throw 'Stock check failed; nothing was changed.' (rolls back). Same check in the server core (RAISE EXCEPTION).
   H-f Audit: the edit shows in the audit log (entity 'purchase_edit', who, when, old -> new total).
  Test: test/core/purchasing/purchase_edit_test.dart (real SQLite): buy 10 @100, sell 4, edit to 8 @120 -> stock 4, avg recomputed per the formula, revision row, outbox entry, workers' pay adjusted; edit to 3 -> refused (would be negative); stale expectedEditCount -> refused; the same revision id applied twice changes nothing the second time.

==================================================================
PHASE H: WORKERS' PAY PILL (REGISTER)
==================================================================
Owner rules: workers unload every purchase into every store and load bulk-order goods into customers' cars. Each product has a workers' price (products.workers_price_minor_units, per BIGGEST unit, set in the item; smaller units scale with Product.workersPriceForUnitIndex). Normal POS sales add nothing. The pill adds up what the workers have earned; the owner checks it and pays all or part from the register, which brings it down (to 0 when paid in full). Workers' pay is NOT a P&L expense (the buying price the owner enters already includes it) and must not appear in the Expenses report. The workers' price a bulk customer pays is normal money in the drawer/bank.

H1. Workers' pay ledger (single source of truth; starts at 0 on upgrade, old purchases and takes count 0).
  Local v51: CREATE TABLE workers_pay_entries (id TEXT PRIMARY KEY, kind TEXT NOT NULL CHECK (kind IN ('PURCHASE','PURCHASE_EDIT','BULK_LOAD','BULK_RETURN','PAYOUT','PAYOUT_VOID')), source_id TEXT, amount_minor_units INTEGER NOT NULL, note TEXT, created_by TEXT NOT NULL, created_at TEXT NOT NULL); CREATE INDEX workers_pay_entries_created ON workers_pay_entries(created_at). Earned = positive, paid = negative. Balance = SUM(amount_minor_units).
  ALTER TABLE direct_purchase_lines ADD workers_price_minor_units INTEGER (snapshot per BILLED unit of that line; NULL on old rows = 0). ALTER TABLE cash_movements ADD purpose TEXT (NULL = normal; 'WORKERS_PAY' for payouts).
  Server 20270121: the same table plus customer_id uuid NOT NULL, RLS like the cash-movements table, CHECK on kind; the same two columns; sync entity 'workers_pay_entry' (push apply branch + pull applier); pos-api actions get_workers_pay (balance + entries) and pay_workers (owner only).
  Writers (each in the SAME transaction as its business write, each with an outbox entry):
   - Server writers live in: public.pos_apply_direct_purchase (copy 20261230000000_purchase_unit_factor_and_sale_factor_check.sql lines 98-305 + its grants; both pos-api procurement_actions.ts:608 and the direct_purchase sync branch call it), public.pos_bulk_order_take_core (copy 20270118000000_bulk_orders.sql lines 855-1041 + grants), public.pos_purchase_edit_core (G1), and a new public.pos_pay_workers(p_customer uuid, p_user text, p_amount bigint, p_note text, p_movement_id text) RETURNS jsonb (owner only via v_role/pos_bulk_order_is_owner, refuses amount > balance, calls public.pos_add_cash_movement(p_customer, p_user, <open shift via public.pos_ensure_shift(p_customer, p_user, NULL)>, 'WITHDRAWAL', p_amount, 'Workers'' pay', NULL, p_movement_id, 'WORKERS_PAY') then inserts the PAYOUT entry 'wp:pay:'||p_movement_id; REVOKE ALL ON FUNCTION public.pos_pay_workers(uuid, text, bigint, text, text) FROM PUBLIC, anon, authenticated; GRANT EXECUTE ON FUNCTION public.pos_pay_workers(uuid, text, bigint, text, text) TO service_role, postgres). In pos_apply_direct_purchase, pos_bulk_order_take_core and pos_purchase_edit_core, insert the workers_pay_entries row immediately after the purchase/take lines are inserted, in the same transaction. pos-api: actions get_workers_pay and pay_workers in a new modules/register/workers_pay.ts, registered in index.ts and shared/authorization.ts (["register"]; pay_workers additionally owner-only inside the SQL).
   - createPurchase (sqflite_direct_purchase_repository + server pos_apply_direct_purchase): per line, snapshot = workers_price_minor_units scaled from the biggest unit to the line's unit (CostMath.scaleByRatio(product.workersPriceMinorUnits, unit_factor_milliunits, product.unitFactorMilliunitsAt(0))); store it on the line; insert ONE entry kind 'PURCHASE', source_id = purchase id, amount = SUM(MoneyUtils.tryLineTotalMinorUnits(snapshot, quantity_milliunits)). No entry when the sum is 0.
   - editPurchase (G1): entry 'PURCHASE_EDIT', amount = newSum - oldSum (none if 0). New lines take the product's CURRENT workers' price; unchanged lines keep their snapshot.
   - bulk take (sqflite_bulk_order_repository.take + server take core): entry 'BULK_LOAD', source_id = take id, amount = workers' price of the taken quantity (same formula as BulkOrderMath.lineWorkersTotal applied to the take quantity). untake/return: 'BULK_RETURN' with the negative amount.
   - payout (H2): 'PAYOUT', negative. Every payout also writes an audit row 'WORKERS_PAID' ("Paid workers 4,000.00 Br"); a PAYOUT_VOID writes 'WORKERS_PAY_VOIDED'. When the payout's cash movement is voided through the existing owner-approved cash-void flow (approve step), insert 'PAYOUT_VOID' with the positive amount in the same transaction.
  Entry ids are DETERMINISTIC so the device row and the server row are the same row: PURCHASE 'wp:purchase:<purchaseId>', PURCHASE_EDIT 'wp:pedit:<revisionId>', BULK_LOAD 'wp:load:<takeId>', BULK_RETURN 'wp:return:<takeId>', PAYOUT 'wp:pay:<cashMovementId>', PAYOUT_VOID 'wp:payvoid:<cashMovementId>'. Server cores insert with ON CONFLICT (customer_id, id) DO NOTHING.
  Server sync branch (in the E2 step-3a copy, before `ELSIF rec.entity_type = 'picklist'`), same shape as the bulk_order_payment branch (20270120 lines 2729-2762):
        ELSIF rec.entity_type = 'workers_pay_entry' THEN
          wp := rec.payload->'workers_pay_entry';   -- declare wp jsonb in DECLARE
          IF wp IS NULL OR jsonb_typeof(wp) <> 'object' THEN RAISE EXCEPTION 'Workers pay payload is missing.'; END IF;
          IF wp->>'kind' IN ('PAYOUT','PAYOUT_VOID') AND v_actor_role IS DISTINCT FROM 'OWNER' THEN RAISE EXCEPTION 'Only the owner can pay workers.'; END IF;
          IF wp->>'kind' IN ('PURCHASE','PURCHASE_EDIT','BULK_LOAD','BULK_RETURN') THEN
            NULL;  -- the server writes these itself inside the purchase / edit / take cores with the same id; the device copy is ignored
          ELSE
            INSERT INTO public.workers_pay_entries (customer_id, id, kind, source_id, amount_minor_units, note, created_by, created_at)
            VALUES (p_customer, rec.entity_id, wp->>'kind', wp->>'source_id', (wp->>'amount_minor_units')::bigint, wp->>'note', v_actor_id, COALESCE((wp->>'created_at')::timestamptz, now()))
            ON CONFLICT (customer_id, id) DO NOTHING;
          END IF;
  Local: add 'workers_pay_entry' to SyncEntities (entity name + payloadKeys 'workers_pay_entry') and to the pull applier (INSERT OR IGNORE by id); sync/index.ts: add the pull table workers_pay_entries -> 'workers_pay_entry' and the entity name, like credit_repayments.
  Contract: new pos_contracts WorkersPayRepository { Future<int> balance(); Future<List<WorkersPayEntry>> entries({DateTime? from, DateTime? to}); Future<void> payWorkers({required int amountMinor, required String userId, String? note}); } with sqflite and cloud implementations, wired through AppBackend (native + web). pos_core entity WorkersPayEntry. Add the table to DataExporter/DataImporter.

H2. The pill and the pay dialog in Register.
  Files: frontend/lib/features/register/register_screen.dart, register_kit.dart.
  - Register top bar: TopBarPill "Workers' pay {balance}" (owner and register-tick users). Hidden when balance == 0 AND there is no workers_pay_entries row (any kind) with created_at >= now − 30 days.
  - Tap -> KitDialog "Workers' pay": SummaryRows "Unloading purchases" (PURCHASE + PURCHASE_EDIT since the last moment the running balance was 0), "Loading bulk orders" (BULK_LOAD + BULK_RETURN, same window), "Already paid" (PAYOUT + PAYOUT_VOID, same window), bold "To pay {balance}". Then a LinesTable of the entries in that window: Date | What ("Purchase {ref}", "Bulk order {no}", "Paid") | Amount. Owner only: KitTextField "Amount to pay" prefilled with the full balance (editable, 0 < amount <= balance) and BusyButton "Pay workers".
  - Pay workers (owner only, device and server): ONE transaction inserting a cash_movements row type 'WITHDRAWAL', purpose 'WORKERS_PAY', reason "Workers' pay", the amount, the current shift, AND the PAYOUT entry. Refuse when amount > balance or > cash in the drawer ("Not enough cash in the drawer."). showResult ok "Workers paid".
  - Register day (A5): debitsOut EXCLUDES purpose 'WORKERS_PAY'; new RegisterDay field workersPaid (non-voided WORKERS_PAY withdrawals). _drawerCard shows "Workers' pay  −x" (only if != 0) right after "Cash out"; it counts in sumOut of the one-line check. _drawerBalanceAt already subtracts every withdrawal (no change there).
  - Expenses report tab and every expense total: exclude purpose = 'WORKERS_PAY'. P&L: no change.
  - Drawer: bulk-order CASH payments now count IN FULL (items part + workers part) in _drawerBalanceAt and getRegisterDay/listRegisterDays (A5). Server (20270121, section H2): copy each of these functions ONCE from 20270120000000_round3.sql. For pos_register_day and pos_register_days apply BOTH the A5 edits (split the credit-repayments cash sum into the existing repayments key with id NOT LIKE 'refund:%' and a new key void_refunds_cash = −sum of the id LIKE 'refund:%' rows; add bulk_order_cash; add workers_paid = sum of non-voided WITHDRAWAL rows with purpose 'WORKERS_PAY') AND the H2 edits below, in ONE CREATE OR REPLACE per function — never copy a function twice. For every listed function: replace bp.items_part_minor_units by bp.amount_minor_units inside the bulk_order_payments cash sums (keep the PAYMENT/other-kind sign rule), and where the function sums WITHDRAWAL debits for display, exclude purpose = 'WORKERS_PAY' only in the register-day "debits" figures (the drawer total still subtracts every withdrawal): pos_register_drawer_at (lines 774-850), pos_register_day (852-970), pos_register_days (972-1089), pos_shift_summary (1901-2024), pos_expected_cash (2026-2104), pos_shift_counters (2106-2206), pos_close_shift_unchecked (2208-2327). Copy each function's REVOKE/GRANT lines that follow it. This replaces the round-2 rule "workers' price kept out of the drawer". Update the old tests that asserted the old rule (comment "Round 4: H2").
  Test: test/core/workers_pay/workers_pay_test.dart (real SQLite): purchase 10 carton with workers' price 50/carton -> balance 500; bulk take of 4 carton at 60 -> 740; edit the purchase to 8 -> 640; pay 400 -> balance 240, drawer −400, debitsOut unchanged, workersPaid 400; void the payout -> 640.

==================================================================
PHASE I: BULK ORDERS REWORK
==================================================================
Owner rules: bulk orders are sold ONLY to customers the owner puts on the bulk-order list (the owner picks an existing customer or creates one there; cashiers cannot add). Each list customer has a fixed price per item; an item without a set price uses the normal selling price. The cashier cannot change prices; the owner can override a price on one order. Steps: Created (cashier or owner) -> Paid (owner) -> Released (owner) -> workers load (Give in Warehouse, F1) -> Finished. The "Check" step is REMOVED. An unpaid balance is the customer's credit debt (B3).

I1. Bulk-order customer list + price list (data).
  Local v51:
   CREATE TABLE bulk_customers (id TEXT PRIMARY KEY, customer_id TEXT NOT NULL, added_by TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT); CREATE UNIQUE INDEX bulk_customers_customer ON bulk_customers(customer_id) WHERE deleted_at IS NULL;
   CREATE TABLE bulk_customer_prices (id TEXT PRIMARY KEY, customer_id TEXT NOT NULL, product_id TEXT NOT NULL, price_minor_units INTEGER NOT NULL CHECK (price_minor_units >= 0), updated_by TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT); CREATE UNIQUE INDEX bulk_customer_prices_pair ON bulk_customer_prices(customer_id, product_id) WHERE deleted_at IS NULL;
   price_minor_units is per BIGGEST unit; a smaller unit's price follows the same proportional rule as Product.priceForUnitIndex (scale by unitFactorMilliunitsAt(index) / unitFactorMilliunitsAt(0), round half up).
  Data step: insert into bulk_customers every distinct customer_id of existing bulk_orders except 'walk-in' (added_by = that order's created_by), so current customers keep working. Enqueue one `bulk_customer` outbox row per inserted row (entity_id = row.id, payload = the full row), in the same v51 transaction.
  Server 20270121: the same two tables with the tenant customer_id uuid + pos_customer_id, RLS, the partial UNIQUE indexes, sync entities 'bulk_customer' and 'bulk_customer_price' (apply + pull; apply REFUSES rows whose actor is not the owner), pos-api actions list_bulk_customers, save_bulk_customer, remove_bulk_customer, save_bulk_customer_prices (writes owner-only, tenant from the JWT). Add both tables to DataExporter/DataImporter.
  Server sync branches (in the E2 step-3a copy, before `ELSIF rec.entity_type = 'picklist'`), owner check in the same style as the pos_customer branch (20270120 line ~2822: `IF v_actor_role IS DISTINCT FROM 'OWNER' THEN RAISE …`):
        ELSIF rec.entity_type = 'bulk_customer' THEN
          IF v_actor_role IS DISTINCT FROM 'OWNER' THEN RAISE EXCEPTION 'Only the owner can change the bulk-order list.'; END IF;
          bc := rec.payload->'bulk_customer';   -- declare bc jsonb
          IF bc IS NULL OR jsonb_typeof(bc) <> 'object' THEN RAISE EXCEPTION 'Bulk customer payload is missing.'; END IF;
          INSERT INTO public.bulk_customers (customer_id, id, pos_customer_id, added_by, created_at, updated_at, deleted_at)
          VALUES (p_customer, rec.entity_id, bc->>'customer_id', v_actor_id, COALESCE((bc->>'created_at')::timestamptz, now()), COALESCE((bc->>'updated_at')::timestamptz, now()), NULLIF(bc->>'deleted_at','')::timestamptz)
          ON CONFLICT (customer_id, id) DO UPDATE SET deleted_at = EXCLUDED.deleted_at, updated_at = EXCLUDED.updated_at
            WHERE public.bulk_customers.updated_at < EXCLUDED.updated_at;
        ELSIF rec.entity_type = 'bulk_customer_price' THEN
          (same owner check; payload key 'bulk_customer_price'; INSERT INTO public.bulk_customer_prices (customer_id, id, pos_customer_id, product_id, price_minor_units, updated_by, created_at, updated_at, deleted_at) … ON CONFLICT (customer_id, id) DO UPDATE SET price_minor_units = EXCLUDED.price_minor_units, deleted_at = EXCLUDED.deleted_at, updated_at = EXCLUDED.updated_at, updated_by = EXCLUDED.updated_by WHERE public.bulk_customer_prices.updated_at < EXCLUDED.updated_at;)
    Both server tables: PRIMARY KEY (customer_id, id), CHECK (price_minor_units >= 0) on prices, RLS enabled, grants like sale_revisions (20270120 lines 49-60). Local: add both to SyncEntities (names + payloadKeys) and to the pull applier (upsert by id, newer updated_at wins); sync/index.ts: add the two pull tables and entity names like pos_customers.
  Contract (BulkOrderRepository in pos_contracts): Future<List<BulkCustomer>> listBulkCustomers(); Future<void> addBulkCustomer(String customerId, {required String userId}); Future<void> removeBulkCustomer(String customerId, {required String userId}); Future<Map<String,int>> customerPrices(String customerId); Future<void> saveCustomerPrices(String customerId, Map<String,int> pricesByProduct, {required String userId}). Owner-only checks in sqflite and on the server. BulkCustomer { PosCustomer customer; int openOrders; int owed }.
  Save rule (sqflite save + server save core): a NEW order's customer must be on the bulk list ('This customer is not on the bulk-order list.'). Existing orders (I0) are exempt.
  Price rule: for a NON-owner, every line's unit_price_minor_units is computed AT SAVE TIME and any price in the payload is ignored:
     base = the customer's bulk_customer_prices.price_minor_units for that product (per biggest unit) if a live row exists, else the product's selling price for the line's unit;
     line price = base when the line's unit_factor_milliunits equals the product's biggest-unit factor; otherwise, if there is no customer price and the product's pack_units_json has an entry for the line's unit with a configured price, that configured price; otherwise round_half_up(base * unit_factor_milliunits / biggestUnitFactor).
  Locally use Product.priceForUnitIndex / unitFactorMilliunitsAt for the selling-price fallback and CostMath.scaleByRatio for the customer price. On the server write it once as public.pos_bulk_line_price(p_customer uuid, p_pos_customer text, p_product text, p_unit_label text, p_unit_factor bigint) RETURNS bigint (reads pos_products.selling_price_minor_units, pos_products.pack_units_json, bulk_customer_prices) and call it from save_core.
  For the OWNER the sent price is kept (override).

I2. Remove the Check step.
  Local (sqflite_bulk_order_repository.dart): markPaidStep becomes owner-only (throw 'Only the owner can do this.' otherwise) and, in the same transaction, sets checked_at/checked_by = now/owner when they are NULL and stamps every live line's unit_cost_mm from products.avg_cost_mm (what check() did, ~line 660-680), then sets paid_step_at/by. release requires paid_step_at != NULL ('Mark the order paid first.') and no longer looks at checked_at alone (~line 743). Delete check() and uncheck() (~640-700).
  Contract/cloud/web: delete check() and uncheck() from backend/dart/pos_contracts/lib/src/repositories/bulk_order_repository.dart (lines 63-66) and backend/dart/pos_cloud_engine/lib/src/repositories/bulk_orders/cloud_bulk_order_repository.dart (lines 91-97); in pos-api delete checkBulkOrder / uncheckBulkOrder (modules/bulk_orders/bulk_order_actions.ts lines ~103-125), the routes check_bulk_order / uncheck_bulk_order (index.ts lines 134-135) and their entries in shared/authorization.ts (lines 66-67).
  Server (20270121):
   - DROP FUNCTION public.pos_bulk_order_check(uuid, text, text); DROP FUNCTION public.pos_bulk_order_uncheck(uuid, text, text).
   - Replace public.pos_bulk_order_mark_paid_step(uuid, text, text) (today 20270120 lines 126-146: a plain UPDATE with NO owner check and no cost stamping) with this body, in the same style as pos_bulk_order_release (20270118 lines 1283-1307):
       IF NOT public.pos_bulk_order_is_owner(p_customer, p_actor) THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
       v_payload := public.pos_bulk_order_payload(p_customer, p_order_id);
       IF v_payload IS NULL THEN RAISE EXCEPTION 'Bulk order not found.'; END IF;
       IF v_payload->'bulk_order'->>'paid_step_at' IS NOT NULL THEN RAISE EXCEPTION 'This order is already marked paid.'; END IF;
       IF v_payload->'bulk_order'->>'checked_at' IS NULL THEN
         v_payload := jsonb_set(jsonb_set(v_payload, '{bulk_order,checked_at}', to_jsonb(now())), '{bulk_order,checked_by}', to_jsonb(p_actor));
       END IF;
       v_payload := jsonb_set(jsonb_set(v_payload, '{bulk_order,paid_step_at}', to_jsonb(now())), '{bulk_order,paid_step_by}', to_jsonb(p_actor));
       PERFORM public.pos_bulk_order_save_core(p_customer, p_actor, v_payload, false);
     (save_core's existing "checked_at NULL -> NOT NULL" branch, 20270120 lines 1553-1560, stamps the line costs.) Keep SET search_path = '' and the grants.
   - pos_bulk_order_release (copy 20270118 lines 1283-1311): after the payload NULL check add IF v_payload->'bulk_order'->>'paid_step_at' IS NULL THEN RAISE EXCEPTION 'Mark the order paid first.'; END IF;
   - pos_bulk_order_save_core (copy 20270120 lines 1227-1612 + its grants): (1) in the EDIT branch, when v_existing.released_at IS NULL AND v_released_at IS NOT NULL AND COALESCE(v_existing.paid_step_at, v_paid_step_at) IS NULL, RAISE 'Mark the order paid first.' (covers the sync path); (2) the cashier price rule of I1 (forced price) in the three places that read unit_price_minor_units from the payload (lines 1369, 1474, 1518); (3) the bulk-list rule of I1 in the CREATE branch.
   - backend/supabase/tests/bulk_orders/bulk_orders_test.sql calls pos_bulk_order_check 7 times: replace each call with pos_bulk_order_mark_paid_step(…same args…) and adjust the expectations that assumed a separate check step (comment "Round 4: I2").
  UI: remove every "Check", "Remove check", "To check" button, pill and chip (bulk_orders_screen.dart, bulk_order_editor_screen.dart ~961-966, bulk_order_print.dart). Steps stepper: Created -> Paid -> Released -> Loading -> Finished.
  "Paid…" (owner): opens the existing payment dialog (cash / bank / mix; partial allowed; 0 allowed = all on credit), then calls markPaidStep. Whatever is unpaid is the customer's debt (B3).

I3. Bulk orders screen = customer list first.
  File: frontend/lib/features/bulk_orders/bulk_orders_screen.dart (rewrite the body; keep the class name and existing constructor params, add what you need).
  - Level 1: AppTopBar "Bulk orders" with TopBarPill "+ Add customer" (owner only). SearchBox. A list in the customers_screen style: No. | Customer (name + phone) | Open orders | Owes (red when > 0). Empty state "No bulk-order customers yet."
  - "+ Add customer" (owner): KitDialog with the existing customer_picker (type-ahead over saved customers) and a "New customer" link that opens the existing customer form; then addBulkCustomer.
  - Tap a customer -> Level 2 (push): AppTopBar "{name}" with TopBarPill "+ New bulk order" and MoreMenu "Prices for {name}" (owner), "Remove from list" (owner; refused while the customer has open orders). KPI row: Owes, Open orders, Last order. Below: that customer's orders as the existing history cards (status per A14 with B3 remaining), pills All / Open / Finished.
  - "Prices for {name}" (owner): a screen with SearchBox over products and a LinesTable Item | Unit | Normal price | Customer price (editable KitTextField; empty = normal price). Save -> saveCustomerPrices.
  - "+ New bulk order" opens BulkOrderEditorScreen with the customer fixed and the store empty.
  - Do not re-add the tabRequest parameter (A11 removed it).
  - The old shell hook onOpenBulkOrders / _bulkOrdersTabRequest is deleted in A11.

I4. Bulk order editor.
  File: bulk_order_editor_screen.dart.
  - The customer comes from Level 2 and cannot be changed (remove the picker). I0 still applies to old orders.
  - Picking an item fills the price from customerPrices (or the selling price). For a non-owner the price cell is read-only text; for the owner it is editable and an edited price shows a small grey "changed" tag. C5 below-cost confirm applies for the owner.
  - Totals: Items total, Workers' price (with its breakdown line), Grand total, Paid, Left to pay (B3 remaining).
  - Buttons by step: Created -> "Save" (anyone with bulk_orders), "Paid…" (owner). Paid -> "Release" (owner), "Record payment" (anyone, while left > 0). Released -> goods are given in Warehouse (F1); the editor shows Given / Left per line read-only. 3-dot: Print, Cancel order (owner, while nothing given), Remove release (owner, while nothing given; A14).
  Test: test/core/bulk_orders/bulk_round4_test.dart (real SQLite): cashier saves an order for a list customer with a customer price -> line price forced to it even when another price was sent; customer not on the list -> refused; owner override kept; markPaidStep sets checked_at; release before Paid -> refused; a repayment on the customer page brings the order's remaining to 0 (B3); a take writes a BULK_LOAD entry (H1).


I0. Old bulk orders (the "Pick a saved customer" error on B-222331).
  Cause (verified): 2 of the owner's 3 orders were saved with customer_id 'walk-in'; the editor drops "Walk-in Customer" from its customer list, so _customer becomes null on open and every save fails.
  Fix: bulk_order_editor_screen _initAsync (~165): if the order's customer is not in the list, load it with creditRepository (listCustomers includes it) and show it as a read-only customer chip with the note "Old order". Saving/paying/checking an existing order never requires a customer change. New orders still require a customer from the bulk-order customer list (Phase I).

==================================================================
PHASE J: SMALL CONSISTENCY FIXES (verified)
==================================================================

J1. Audit log shows raw ids and raw quantities ("Bulk order 22e8ea56-…", "Took 190000 of zeyt", "Customer: a119fed1-…") and repeats words ("Edited bulk order Edited bulk order …").
  Writers: sqflite_bulk_order_repository.dart and sqflite_credit_repository.dart (and the matching server functions in 20270121 if they write audit rows): write the order number label (BulkOrder.numberLabel, or "B-" + first 6 chars of the id upper-case while unsynced), the customer NAME, and quantities as product.formatStockBreakdown(milli) (or MoneyUtils.milliunitsToString(milli) + ' ' + unit). New audit rows from Round 4 (purchase_edit, workers' pay, bulk customers, prices) follow the same style.
  Screen: features/audit/audit_log_screen.dart _plainAction: when details already start with a capital-letter sentence, show details only (no prefix). For OLD rows, replace any UUID in the text with "#" + first 6 chars upper-case (regex [0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}).

J2. One money format: frontend/lib/features/inventory/item_detail_screen.dart line 1180 returns 'Birr ${MoneyUtils.minorUnitsToString(minorUnits)}'; replace with `return formatMoney(minorUnits);` (import the ui_kit barrel if missing). This is the only "Birr" in frontend/lib.

J3. Screens show old data after a change elsewhere (seen on Customers, Bulk orders, Warehouse after a sale or repayment).
  Add frontend/lib/core/shell/refreshable_tab.dart: `mixin RefreshableTab<T extends StatefulWidget> on State<T> { void refreshTab(); }`. Implement it in the State of: Customers, Bulk orders, Warehouse, Pickups, Register, Dashboard, Inventory, Purchased (refreshTab = their existing reload method). Both shells: when a sidebar/bottom tab is selected (also when re-selected), call refreshTab() on that tab's state through a GlobalKey (the shells already hold keys for some tabs, e.g. _purchasedKey; add the rest).

== 9. FINAL REPORT (max 40 lines) ==
Round 4 report
- Items: one line per ID: done / partial (why) / skipped (why)
- Schema: v51 steps added (list); server: 20270121 objects added (list)
- Tests: flutter analyze --fatal-infos (exit code); flutter test X passed / Y skipped / Z failed (exact); pos_core/pos_local_engine dart test counts; deno check result; SQL suites N/N
- Old tests changed (file: why, one line each)
- Files deleted
- Anything the owner must check by hand
Update docs ONLY in: docs/DATABASE.md (v51 steps), backend/supabase/migrations/README.md (20270121 objects), docs/architecture/verification-history.md (the results above). No other docs.
