# Round 5: prompt for the implementation agent

Written 2026-12-21 by the architect, after the owner's round 5 recording, his fix/skip picks, his answers to 21 questions and his approval of the 13 mockups. Paste everything between the two lines into the agent as one message. Every cause below was checked against local commit f46c409 "Round 4" (schema v51, last server migration 20270121).

The architect already copied the 13 mockup PNGs into `C:\Users\www\wholesale_pos\docs\tasks\round5-mockups\` and this file into `docs\tasks\ROUND5-PROMPT.md`.

---

```text
ROUND 5. You implement a fixed list of fixes and features in the wholesale POS. The architect already found every cause and made every design decision. The owner approved the screens as mockups. Your job is to implement exactly what is written. Do not redesign, do not "improve" other things, do not ask questions the spec answers. If something here is truly impossible, write it in the progress file, skip it, and continue.

Keep a progress file docs/tasks/ROUND5-PROGRESS.md: one line per item ID (done / partial + why / skipped + why). If you run out of time, the next agent continues from that file.

Mockups: docs/tasks/round5-mockups/01-FakturCities.png … 13-PrintFaktur.png. An item that names a mockup must look like it (layout, labels, order of fields). Where the mockup and this text differ, this text wins. If you cannot view the PNGs, follow the text fields and order exactly and ignore visual styling.

== 0. SAFETY RULES (binding) ==
- Production Supabase (project ref trcthxyyuapwavzeisvm) must not be touched. Never run supabase db push, functions deploy, link, or any --linked or --project-ref command.
- NEVER run frontend/test/integration/sync_matrix_live_test.dart.
- Never put a URL, key, password or activation code in code, tests, docs or logs.
- Do not commit, stage, push or deploy. Never git reset / clean / checkout / restore. The owner commits. Always run git as `git --no-optional-locks ...` (a plain git status leaves .git/index.lock behind on this PC).
- Local SQLite schema changes only through _onUpgrade in local_database.dart (additive, guarded with PRAGMA table_info, atomic). schemaVersion becomes 52 (one definition, local_database.dart line 49). Update the version number in CLAUDE.md, .claude/rules/*.md and docs/DATABASE.md.
- Server schema changes go ONLY into ONE new file backend/supabase/migrations/20270122000000_round5.sql. Never edit 20270121 or older. When this spec says "copy function X", copy its LATEST definition (the file named in the item) into 20270122 with CREATE OR REPLACE, keep its REVOKE/GRANT lines, keep SET search_path = '', then make only the listed edits.
- Every business write and its outbox entry commit in the same SQLite transaction. Server authorization comes from the verified JWT only; never trust a customer_id from the request body.
- Licensing and authorization code you were told before not to touch stays untouched. Nothing in this round needs it.

== 1. SPEED RULES (binding: the owner wants this finished fast) ==
S1. This message is the spec. Do NOT read docs/, do NOT run graphify, do NOT sweep the disk or grep the whole repo "to understand". Open only the files named in an item, plus a file you must edit because the compiler tells you. Targeted greps for a string or symbol named in an item, inside the files or folders that item names, are allowed (and are how you find a line when the numbers below have shifted). Line numbers are from commit f46c409; if a line moved, find the quoted text near it. SQL: when copying a server function, first grep `CREATE OR REPLACE FUNCTION public.<name>` across backend/supabase/migrations/ and copy the body from the NEWEST file that defines it (highest timestamp), not the line-numbered one; if the newest file differs from the file this spec names, note it on that item's progress line.
S2. Do NOT run the full flutter test suite while working. After each item run only the test files you touched or created (flutter test <file>). Run `flutter analyze --fatal-infos` once per phase, not after every edit.
S3. Only at the very end, after the last phase compiles, run ONCE: flutter analyze --fatal-infos; flutter test in 4 chunks with -j 2 like Round 4 (the full run crashes this 8 GB PC): test/core, test/features, test/architecture_test.dart + test/widget_test*.dart, then everything else; dart test in each backend/dart package you changed; deno check on pos-api/index.ts and sync/index.ts; backend/supabase/scripts/run_sql_suites.sh against the Docker-free cluster the owner used in Round 4 (PG at port 55432). If a test fails, re-run only the failing files while fixing.
S4. Tests to write: only the ones listed under "Test" in each item. Keep them small (one file per item unless the item says to add to another file), real SQLite like the existing tests. No golden tests. No tests for pure UI moves.
S5. When an old test breaks because a screen moved, a label changed or a widget was renamed, update its finder or navigation only. Never delete a scenario and never weaken a money/stock assertion. If an old test asserts behaviour this spec changes on purpose, change the expected value and add a comment "Round 5: <item ID>". The behaviour changes on purpose in this round: qty defaults (A2), faktur stock moves at create instead of at give (C4), release no longer needs payment (C6), faktur debt left Customers credit (C10), the walk-in customer is now "Berari" (B1), check/uncheck do not exist (already Round 4).
S6. No refactors outside the items. No renames outside the items: code identifiers, table names, sync entity names, feature keys ('bulk_orders', 'bulk_orders_take') and file names stay "bulk"; only user-facing text becomes "Faktur". No new packages.
S7. Progress lines short. Report: docs/tasks/ROUND5-REPORT-TEMPLATE.md already exists. At the end of EACH phase, fill that phase's block in it (edit the file in place, do not rewrite other blocks). Do not reconstruct the report from memory at the end: the full report is that file. Your final chat message (max 45 lines) is its "Final" block plus every line that is not "done" (format at the end).
S8. Work in phase order A, B, C, D, E, F, G, H, I. Each phase must compile before the next starts. Write a progress line after EACH item. Where an item lists "Progress IDs", write one progress line per sub-ID instead (in the listed order), so a half-done item shows exactly which part is missing.
S9. ONE local upgrade block: add `if (oldVersion < 52) { await _applyRound5(db); }` after the v51 block (local_database.dart ~line 1194) AND call `await _applyRound5(db);` in _onCreate right after `await _applyRound4BulkCustomers(db);` (~line 2535). _applyRound5 runs these steps in this order, each guarded: B1 (Berari seed), A10 (customer numbers), C3 (faktur_cities + bulk_customers.city_id), C4 (bulk_order_takes rebuild), C7 (bulk_order_payments.group_id). Extend frontend/test/fixtures/database with a v51 fixture upgrade case the same way the Round 4 fresh_v51 snapshot was done (fresh_v52 snapshot must equal an upgraded v51).
S10. ONE server file 20270122000000_round5.sql. Sections in this exact order, each starting with a banner `-- === ROUND5: <ID> <short name> ===`: A4 (pos_purchase_edit_core), A14 (pos_sales_totals, pos_revenue_trend, pos_product_summary), B1 (Berari seed rows), C3 (faktur_cities, bulk_customers.city_id), C4 (bulk_order_takes changes, pos_bulk_order_reserve_core, pos_bulk_order_reserve_web, pos_bulk_order_take_core), C5 (pos_bulk_order_save_core, pos_bulk_order_cancel_lines), C6 (pos_bulk_order_release), C7 (bulk_order_payments.group_id, pos_bulk_order_pay_core, pos_faktur_pay, pos_bulk_order_json if it lists payment columns), C10 (pos_credit_customer_balances), SYNC (one copy of pos_sync_apply_inventory_base carrying every Round 5 sync branch). Within a section order statements so the file applies top to bottom. Write ONE SQL test file backend/supabase/tests/round5_test.sql (add it to .github/workflows/ci.yml and backend/supabase/scripts/run_sql_suites.sh exactly like round4_test.sql) covering: purchase edit on drifted history passes and negative is refused; faktur create deducts stock and is refused when short; take moves no stock; cancel returns stock; pos_faktur_pay splits oldest-first and refuses overpay; Berari loan refused; Berari delete refused; pos_sales_totals revenue = sales + faktur exactly once.

== 2. GET THE CODE ==
Repo: C:\Users\www\wholesale_pos (Git Bash: /c/Users/www/wholesale_pos). `git --no-optional-locks status` must show a clean tree on main at f46c409 "Round 4" (the new docs/tasks/round5-mockups/ folder and docs/tasks/ROUND5-PROMPT.md may be untracked; that is fine). If anything else is dirty, stop and ask the owner.

== 3. SHARED KIT (reuse; do not invent widgets) ==
frontend/lib/core/theme/ui_kit/ (barrel ui_kit.dart): AppTopBar, TopBarPill, MoreMenu/MoreMenuItem, AppPillBar/AppPillItem, AppSegmented, SearchBox, StatusChip/StatusTone, BusyButton, KitCard, KitCardTitle, KitLabel, KitTextField, KitSelect, SummaryRow, KpiLetterTile, KitDialog, confirmAction, EditorLayout, EditorBottomBar, LinesTable/LinesTableColumn, QtyStepper, formatMoney, formatQty, formatDayShort.
frontend/lib/core/feedback/: showResult, friendlyError, runAction.
frontend/lib/core/history/: HistoryScreen, HistorySource, HistoryEntry, HistoryCard, HistoryPreviewScaffold, HistorySummary.
Wording rules (all new UI text): money "1,250.00 Br" via formatMoney; dates through the G0/A13 helpers only; no explanatory subtitles under headers; errors through showResult(ok:false) with a plain sentence, never raw "Exception:"; counts through the A11 plural helper.
User-facing text = anything rendered in the UI or matched by a test finder. NOT user-facing: code identifiers, enum values, DB strings, sync entity names, log strings.
Both shells: navigation lives twice, in frontend/lib/main.dart (native) AND frontend/lib/app_shell.dart (web). Every nav change must be done in BOTH.
Web parity: every repository method you add or change exists on BOTH backends: the Sqflite repository (pos_local_engine), the Cloud repository (pos_cloud_engine, which calls a pos-api action), the pos-api action (backend/supabase/functions/pos-api, registered in index.ts ACTIONS and in shared/authorization.ts like the Round 4 bulk-customer actions at authorization.ts lines 71-73 and 136), and the server SQL. Sync: a new local table that must reach the cloud gets a SyncEntities constant (backend/dart/pos_contracts/lib/src/sync/sync_outbox_entry.dart ~line 119), a pull entry in sync/index.ts (next to bulk_customers ~line 220 plus its entity-name aliases ~line 242), a pull branch in sync_pull_applier.dart (copy the bulk_customers branch ~line 1377-1430) and data_exporter/importer entries (next to bulk_customers, data_exporter.dart ~line 256-311). Copy the Round 4 bulk_customers plumbing exactly; it is the template for C3.

==================================================================
THE FAKTUR MODEL (read once; every C/D/E/F item follows it)
==================================================================
A faktur is the old bulk order with new rules. Tables bulk_orders, bulk_order_lines, bulk_order_takes, bulk_order_payments, bulk_customers, bulk_customer_prices stay. The owner WIPES the shop data before using Round 5, so no old bulk data is converted; code must still not crash on old rows.
M1. Number: BulkOrder.numberLabel becomes 'F-' + order_no padded to 5 digits ('F-00012'). Locally a new faktur gets order_no = MAX(order_no)+1 in the same transaction (the server trigger pos_assign_bulk_order_no still assigns its own on insert; with one till they agree). The 6-character fallback stays for rows without a number, with prefix 'F-'.
M2. Creating a faktur IS the sale. At create: checked_at = created_at, checked_by = creator, every line's unit_cost_mm = products.avg_cost_mm, and the stock of every line is taken out of the faktur's store at once ("reserved"). If any line needs more than the store has, the create is refused and nothing is written. All existing reports that read checked_at (dashboard, P&L, faktur report) therefore count the faktur on the day it was created, with no change to them.
M3. Giving goods in the warehouse (take) moves NO stock any more (the stock left at create). A take only records what was handed over and writes the workers' pay entry (BULK_LOAD), as today. A return (untake, owner) moves no stock either and writes BULK_RETURN, as today.
M4. Editing a line's quantity, adding a line, deleting an untaken line or cancelling untaken quantity changes the stock by the difference ("reserve delta"). Reserved quantity of an order per product = sum over live lines (deleted_at IS NULL) of smallest-unit(quantity − cancelled). Delta = after − before; a positive delta goes out of stock (refused when short), a negative delta comes back in at the line's unit_cost_mm. A cancelled order reserves 0.
M5. Money: the customer owes each faktur's grand total (items + workers' price) from creation. Faktur debt lives ONLY in Faktur. It is never part of Customers credit, Customers "Owes", customer rounds or credit repayments (C10).
M6. Payments: owner only. One payment (cash + bank) is split across the customer's open fakturs OLDEST FIRST (created_at, then id) into ordinary bulk_order_payments rows that share one group_id (receipt "PAY-" + first 6 chars of the group id, upper-case). No overpay. Full = cash + bank equals what is due; Partial = above 0 and below what is due; the rest simply stays owed on the fakturs.
M7. Previous balance of a faktur = what the same customer still owed on their older (created before it, not cancelled) fakturs AT THE MOMENT this faktur was created: sum over older fakturs of (grand total − their payments made before this faktur's created_at). It is shown under Workers' price and above Grand total in the editor, the detail and the print. Grand total on screen = this faktur's own total + previous balance. "Paid" on the detail/print = payments on this faktur + payments on the older fakturs made at or after this faktur's created_at. "Remaining" = Grand total − Paid, which always equals this faktur's balance + the older fakturs' current balances (assert it in the C8 test). The faktur's own sale amount never includes the previous balance. Mockup check: F-00012 own 937,600 + previous 39,600 = 977,200; paid 900,000 (39,600 to F-00011 + 860,400 to F-00012); remaining 77,200.
M8. Steps: Created (sale recorded, stock reserved) → Released (owner) → Loading (some given) → Finished (every live line fully given OR left for pickup). Payment is not a step; the payment chip is derived: "Paid" (balance 0), "Part paid" (0 < paid < total), "Not paid".
M9. Left for pickup: "Customer takes the rest later" writes a take row of kind 'LATER' per line with its untaken quantity (no stock, no workers' pay). Such lines leave Warehouse → Faktur and appear in Pickups → Faktur, where Hand over is an ordinary take.
M10. Who: create and edit before release = owner or cashier with 'bulk_orders'; edit after release = owner; release / remove release / payments / cancel / price change = owner; give and "takes the rest later" = owner or 'bulk_orders_take'. Nobody types a price while creating: every line gets the customer's fixed price or the product's selling price (the existing _bulkLinePrice rule) for EVERYONE, owner included. The owner may change a line's price afterwards from the line ⋯ "Change price".

==================================================================
PHASE A: FIXES THE OWNER PICKED (all verified in the code)
==================================================================

A1. Faktur workers' price is 0.00 (sugar has 30 per kuntal; faktur showed 0).
  Cause: backend/dart/pos_local_engine/lib/src/repositories/sqflite_inventory_repository.dart searchProducts (~line 71) selects `p.id, p.name, p.code, p.category, p.unit, p.pack_units_json, p.selling_price_minor_units, p.is_active, p.created_at, p.updated_at, si.on_hand_milliunits, s.name AS store_name` and NOT p.workers_price_minor_units, so Product.fromMap (product.dart:156) gets null and workersPriceForUnitIndex (product.dart:239) returns 0. The editor reads it at bulk_order_editor_screen.dart:905-915 (`..workersMinor = match.product.workersPriceForUnitIndex(0)`).
  Fix: add `p.workers_price_minor_units` to that SELECT (and to any other SELECT in the same file that feeds Product.fromMap for the POS/faktur search; grep "p.selling_price_minor_units" in that file). Do the same in backend/dart/pos_cloud_engine/lib/src/repositories/inventory/cloud_inventory_repository.dart searchProducts and in the pos-api action it calls (grep the action name in pos-api; add workers_price_minor_units to its select list). When the editor changes a line's unit (_unitCell), re-read workersPriceForUnitIndex(newIndex).
  Test: test/features/bulk_orders/faktur_workers_price_test.dart (real SQLite): product with workers price 30 per biggest unit; searchProducts returns it; a faktur line of 50 has lineWorkersTotal 1500.

A2. Quantity fields start at 1. Owner: every default is 0 (empty field, hint "0").
  Files: bulk_order_editor_screen.dart:914 `e.qty.text = '1';` and new_sale_screen.dart:1131 `line.quantity.text = '1';`.
  Fix: both become `''` with hint '0'. A line with qty 0 or empty is "not ready": POS Next and faktur Create stay disabled with the reason "Enter a quantity for {item}." Grep `.text = '1'` in frontend/lib/features and frontend/lib/core/theme/ui_kit; change any other quantity default you find there the same way (not prices, not unit factors). The Give dialog keeps its "Enter a quantity above 0" message (owner: keep).

A3. Order larger than stock must be refused (today faktur "Mark paid" shows "Stock is short … Save anyway" and saved 50 sugar with 4.5 in stock; Warehouse then refused Give).
  POS already refuses ('Insufficient stock in the selected store.', sqflite_sale_repository.dart 309/1376/1391). Faktur: the stock now leaves at create (M2), so the repository refuses (C4). UI: delete the confirmAction "Stock is short"/"Save anyway" block and _stockShortfalls usage in bulk_order_editor_screen.dart (~673-684). In the editor, a line whose smallest-unit qty is more than that store's on-hand turns its stock caption red: "Only {formatStockBreakdown(onHand)} in {store}" and Create/Save stays disabled with that reason (mockup 12 bottom). Same red caption in the POS line (new_sale_screen) where the POS review already sums per product; Next stays disabled. While EDITING an existing faktur the limit for a line is on-hand + what this order already reserves for that product.
  Test: covered by C4 test (refusal) and one widget case in faktur_workers_price_test: qty above stock disables Create.

A4. Purchase edit fails with "Stock check failed; nothing was changed." (recording: 120 → 125 and 130 both failed).
  Cause: the Round 4 H-e self-check compares on_hand with the signed SUM of ALL stock_movements of that store+product (local sqflite_direct_purchase_repository.dart ~722-752; server pos_purchase_edit_core 20270121 ~3125-3152). Any older drift (movements of other kinds, rows from before movements existed) makes every edit fail even when the edit itself is right.
  Fix (owner: "the smartest option" = check only what this edit did):
   - Local: before the delta loop (~line 531, `final appliedKeys = <String>[];`) read on_hand of every key in deltas into `Map<String,int> onHandBefore` (store_inventory row; 0 when missing). Replace the whole H-e loop with: for every applied key, onHandAfter must equal onHandBefore[key] + deltas[key], and onHandAfter must be >= 0. Messages: drift -> 'Stock check failed; nothing was changed.'; negative -> 'This change would make {product} negative in {store}.' (product/store names from products/stores). Same transaction, so a throw rolls back.
   - Server: copy pos_purchase_edit_core (latest: 20270121 line 2795 to its GRANT ~3279) and make the same change: build a jsonb map of on-hand before pos_apply_stock_operation for every entry of v_touched, and replace the H-e loop with the before + delta = after and after >= 0 checks (same messages).
  Test: test/core/purchasing/purchase_edit_round5_test.dart (real SQLite): insert a store_inventory row whose on_hand does NOT match its movements (drift), edit the purchase qty 120 -> 125 -> on_hand +5, succeeds; edit that would make stock negative -> refused, nothing changed. SQL suite case in round5_test.sql.

A5. Settings → Audit log and Users have no back button.
  Files: frontend/lib/features/audit/audit_log_screen.dart ~297 `AppTopBar(title: 'Audit logs', showBack: false, …)`, frontend/lib/features/users/user_management_screen.dart ~270 `AppTopBar(title: 'Users', showBack: false, …)`. Both are pushed from settings_screen.dart:620-650.
  Fix: `showBack: Navigator.of(context).canPop()` in both.

A6. Customer page tiles do not add up (recording: Borrowed 115,000, Repaid −23,000, Still owes 20,000).
  File: frontend/lib/features/credit/customer_credit_screen.dart _load (~117-205).
  Causes (verified): (a) the sales feeding the debts come from getSales(period: _period.range) with NO status filter, so voided credit sales count as borrowed and only the chosen period is included, while repayments are all-time; (b) a 'refund:' row in credit_repayments (money given back for a voided sale, negative cash) is added to "Repaid", so Repaid goes negative.
  Fix:
   - Debts: getSales(userId, status: 'COMPLETED') with NO period (all time), customer filter as now; amount per sale = sale.loanMinorUnits − that sale's LOAN cancel credits (the same remainder the credit repository's customer total uses, sqflite_credit_repository.dart ~44-52). Add `Future<Map<String,int>> loanCancelCredits(String customerId)` to CreditRepository (contract credit_repository.dart, after customerOutstandingMinorUnits ~line 61). Local: SELECT pk.sale_id, SUM(pk.refund_minor_units) FROM sale_pickups pk JOIN sales s ON s.id = pk.sale_id WHERE s.customer_id = ? AND pk.kind = 'CANCEL' AND pk.refund_method = 'LOAN' GROUP BY pk.sale_id. Cloud: new pos-api action 'loan_cancel_credits' (feature 'pos') with the same query on sale_pickups joined to sales.credit_customer_id. Use the same per-sale amount in frontend/lib/core/credit/customer_balances.dart.
   - The period picker only filters which history cards are shown; it never changes debts, rounds or tiles.
   - Rounds/tiles: events = debts (borrowed) + repayment rows whose id does NOT start with 'refund:' (repaid) + refund rows as a separate event field `refunded` (positive number). CreditEvent gets `final int refunded` (default 0); buildCreditRounds treats it as running += refunded (it raises the debt back). CreditRound gets `refunded`.
   - Tiles: "Borrowed this round", "Repaid this round", and when refunded > 0 a third small line under Repaid "Refunded {x}"; "Still owes" stays the repository figure. Add the one-line check under the tiles exactly like Register: "Borrowed {b} − Repaid {r} + Refunded {f} = {owes}"; red with " (does not match)" when b − r + f != Still owes for the open round. (For a customer with no closed round this must always match; C10 removes faktur from both sides.)
  Test: backend/dart/pos_core/test/credit_rounds_test.dart add: borrow 100 (sale), repay 100, void-refund 30 -> one open round, borrowed 100, repaid 100, refunded 30, running 30. And test/features/credit/customer_tiles_round5_test.dart (real SQLite): credit sale 115,000, a second credit sale 7,000 that is then voided, repayment 88,000 -> tiles Borrowed 115,000, Repaid 88,000, Still owes 27,000 and the check line matches.

A7. Workers' pay list shows a raw purchase UUID ("Purchase 3f0c…").
  Writers: sqflite_direct_purchase_repository.dart ~254-262 note 'Purchase $purchaseDbId'; purchase edit note 'Purchase edit $purchaseId' (~line 710); sqflite_bulk_order_repository.dart _takeCore notes 'Bulk order ${order.id}' / 'Bulk order return ${order.id}'. Same notes in the server copies you touch (pos_apply_direct_purchase is NOT copied this round; leave its server note).
  Fix: new notes: purchase 'Purchase DP-XXXXXXXX' (same reference as purchaseReference in purchased_screen.dart: 'DP-' + first 8 chars of the id, upper-case), purchase edit 'Purchase edit DP-XXXXXXXX', faktur take '{F-number} · {item} {qty}', return 'Return {F-number} · {item} {qty}' (qty via formatStockBreakdown like the audit text). Dialog register_kit.dart what() (~725): when a note contains a UUID (regex [0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}), replace it with 'DP-' + its first 8 chars upper-case for PURCHASE/PURCHASE_EDIT kinds and 'F-' + first 6 chars upper-case for BULK_* kinds (old rows and server rows).

A8. Pay workers (the owner did not press it; "if something is missing fix it").
  Verified present: register_screen.dart:205-225 _openWorkersPay; register_kit.dart:860-892 dialog; SqfliteWorkersPayRepository.payWorkers (owner only, balance check, drawer check, WITHDRAWAL purpose WORKERS_PAY + PAYOUT entry).
  Missing: a non-owner sees the dialog with no explanation. Fix: for a non-owner the dialog shows the ledger and, instead of the Pay button, a grey line "Only the owner can pay workers." Also make sure the dialog's amount field starts empty with hint '0.00' and has an "All" shortcut (= balance).
  Test: test/features/register/workers_pay_round5_test.dart (real SQLite): open shift with 10,000 cash, a faktur take writing BULK_LOAD 1,500, payWorkers(1,500) by owner -> balance 0, getRegisterDay workersPaid 1,500, drawerEnd down 1,500, reconciles true; cashier -> refused 'Only the owner can pay workers.'.

A9. Purchased count stays at 18 after a new purchase.
  File: frontend/lib/features/inventory/purchased_screen.dart PurchaseHistorySource.load (~196-228).
  Cause: the loader pages purchases ordered by purchased_at DESC as TEXT and stops at the first row before the range start. purchased_at is stored in two formats (local naive strings and UTC '…Z' strings from the purchase edit, which uses DateTime.now().toUtc()), so text order is not time order and the loop can stop early and drop rows.
  Fix: remove the early `break` on reachedStart: page through all pages (stop only when a page is shorter than _pageSize) and filter each purchase by parsed time. Also in sqflite_direct_purchase_repository.dart getPurchases (~847) keep orderBy but this screen no longer depends on it. In the purchase edit (sqflite_direct_purchase_repository ~516) keep storing times as they are (do not migrate data).
  Test: test/features/inventory/purchased_count_round5_test.dart: 3 purchases this month, one with a UTC purchased_at string -> source.load(thisMonth) returns 3.

A10. Customers "Number" column shows "—" for everyone (numbers are assigned only by the cloud, and cloud sync is off).
  Files: pos_customer.dart numberLabel (line 32, 'C-' + 4 digits), sqflite_credit_repository.dart saveCustomer (~189-215), local_database.dart _applyRound5.
  Fix: saveCustomer: when the row is NEW (existing.isEmpty) and customerNo is null, set customer_no = (SELECT COALESCE(MAX(customer_no), 0) + 1 FROM pos_customers) inside the same transaction as the insert (move the number read into the transaction). _applyRound5 step A10: give every pos_customers row with customer_no NULL a number, 'walk-in' first, then by created_at, id, starting at MAX+1. The server trigger pos_assign_customer_no stays as it is.
  Test: add to customer_tiles_round5_test: two new customers get consecutive numbers; upgrade gives existing NULL rows numbers.

A11. Wrong plurals ("1 items left", "1 sales").
  New helper frontend/lib/core/utils/plural.dart: `String plural(int n, String one, [String? many]) => '$n ${n == 1 ? one : (many ?? '${one}s')}';` (special: plural(n, 'faktur'), plural(n, 'sale'), plural(n, 'item'), plural(n, 'list'), plural(n, 'customer'), plural(n, 'purchase'), plural(n, 'order')).
  Use it at: warehouse_screen.dart 371 and 410 ('$left items left' -> '${plural(left, 'item')} left'), the 'list'/'lists' chip (~451), register_history_screen.dart RegisterDayCard counts (~222-227), purchased_screen.dart 300 ('${visible.length} purchases'), and every other string a grep of frontend/lib/features and frontend/lib/core for `items left|items waiting| sales'| purchases'| customers'| orders'` finds. New UI in this round uses it everywhere.

A12. Register words clash.
  File: register_history_screen.dart RegisterDayPanel tiles (~560-580): the tile labels 'Cash in' / 'Cash out' there mean all money in/out of the drawer, while on the main Register screen "Cash in"/"Cash out" are the manual cash movements. Rename these two tiles to 'Money in' and 'Money out' (values unchanged). RegisterDayCard counts (~222-227): '${day.creditsCount} credits' -> plural(day.creditsCount, 'cash in', 'cash ins'), '${day.debitsCount} debits' -> plural(day.debitsCount, 'cash out', 'cash outs'). The drawer line 'Bulk order payments (cash)' (register_screen.dart _drawerCard) becomes 'Faktur payments (cash)'.

A13. Dates in six formats ("2026-12-19", "21/12/2026", "12/21").
  One style: date "21 Dec 2026", date+time "21 Dec 2026 · 07:49", time "07:49". Changes:
   - core/utils/date_formatter.dart: formatAddisDate returns formatDayShort(toAddisAbabaTime(dt)) (import form_kit or move formatDayShort's month list into date_formatter and let form_kit's formatDayShort call it); formatAddisDateTime returns '${formatAddisDate(dt)} · ${formatAddisTime(dt)}'. Before changing, grep callers (11 files listed by `grep -rln "formatAddisDate(\|formatAddisDateTime(" frontend/lib`) and confirm each only displays the text; if one parses it or uses it as a key, give that caller its own private ISO helper.
   - Replace the hand-made dd/MM/yyyy and ISO splits with formatDayShort: audit_log_screen.dart:424, customers_screen.dart:147-148, item_detail_screen.dart:355 and 1166, reports_screen.dart:320-321, warehouse_shared.dart:59-60, core/printing/monthly_report_loader.dart:13-14.
   - Custom period labels (core/theme/data_kit/period.dart:108 and core/theme/app_design.dart:1006): '17 Dec–19 Dec' (day + short month, no year).
  Test: none (UI text). Fix the finders S5.

A14. Faktur in the Dashboard and Reports totals (owner decision today: ONE combined total), plus a web double-count bug.
  Already correct, do not change: local getDashboardStats revenue/count (sqflite_reporting_repository.dart ~127-160) and the P&L lines (~600-640) count checked bulk orders on checked_at (= created_at from now on, M2). Workers' price is never revenue (owner rule, unchanged).
  Fix:
   - BUG (web dashboard): server pos_sales_totals (20270121 lines 409-484) does `SELECT (res->>'revenue')::bigint + SUM(…) INTO v_bulk_revenue` and then adds res->>'revenue' AGAIN (same for sales_count), so the web dashboard shows sales revenue twice. Copy the function; v_bulk_revenue/v_bulk_count must be the faktur part only.
   - Cash/bank collected tiles: local getDashboardStats cash_revenue/bank_revenue and server pos_sales_totals cash_revenue/bank_revenue add faktur payments made in the range: SUM over bulk_order_payments by created_at, method CASH (resp. BANK), PAYMENT positive, REFUND negative, amount_minor_units (full amount incl. workers' part, the same money the drawer counts).
   - Revenue trend: local getRevenueTrend (sqflite_reporting_repository.dart:33-52) and server pos_revenue_trend (20270121 485-509): add faktur items totals per day on checked_at and +1 count per faktur, exactly the query getDashboardStats uses (~129-147), grouped by day. Local day key = substr(checked_at,1,10) like the sales part; server = (checked_at AT TIME ZONE 'Africa/Addis_Ababa')::date.
   - Top items / product summary: local getProductSalesSummary (~192-280) and server pos_product_summary (latest 20270104): (1) drop the `payment_method IN ('CASH','BANK','MIXED')` filter so credit sales count like the dashboard revenue (Round 4 A11 rule); (2) UNION the faktur lines (live lines of checked orders in range: product_name_snapshot, smallest-unit qty via the same CASE, line total = (quantity − cancelled) * unit_price rounded half up per line). Rows still group by product_name_snapshot.
   - Reports → Sales tab KPIs: if it reads getDashboardStats/report_summary it now includes faktur; add a "Faktur" pill/filter only where the Sales tab already lists sale rows (show faktur rows as "F-00012 · {customer}" with tone blue).
  Test: test/core/reporting/faktur_totals_round5_test.dart (real SQLite): one cash sale 1,000 + one faktur items 5,000 workers 200 paid cash 5,200 -> dashboard revenue 6,000, count 2, cash_revenue 6,200, revenue trend that day 6,000, product summary has both items. SQL: pos_sales_totals revenue = sales + faktur once.

A15. Warehouse faktur detail caption "100000 left" (raw milliunits).
  File: warehouse_screen.dart _BulkGiveDetail _table (~806-811): `sub: left <= 0 ? 'Done ✓' : '$left left'`. Fix: `'${_qty(left, l.unitLabel)} left'` (the helper already used at line 837).

==================================================================
PHASE B: BERARI (the fixed walk-in customer)
==================================================================
Owner rules: one fixed customer named "Berari" = the walk-in customer (id 'walk-in'). Its name is fixed: nobody, not even the owner, can rename it, delete it, give it a phone or put money on credit for it. Old walk-in sales show as Berari. Renaming any other customer updates its name in all history. Berari may use Collect later. Berari never appears in Faktur.

B1. Seed and protect.
  - local_database.dart _applyRound5 step B1: if pos_customers has no row 'walk-in', INSERT ('walk-in', name 'Berari', phone NULL, created_at/updated_at now) and enqueue it once with `SyncOutbox.upsert(db, entityType: SyncEntities.posCustomer, entityId: 'walk-in', payload: {'customer': <the row>})`, the same shape as sqflite_credit_repository._enqueueCustomer (~399-415), only when this step inserted or changed it and only when sync_outbox exists (guard like _applyRound4 ~1299). If the row exists with any other name, a phone or a deleted_at, set name 'Berari', phone NULL and deleted_at NULL (UPDATE, updated_at now, then the same enqueue). DataImporter runs the same step (LocalDatabase.ensureBerari) after it inserts pos_customers, so an old backup cannot bring back another name or lose the row.
  - new_sale_screen.dart 252-275: walkInCustomerName becomes 'Berari'; the seeding block stays as a fallback.
  - Server B1 section: INSERT INTO public.pos_customers (customer_id, id, name, created_at, updated_at) SELECT c.id, 'walk-in', 'Berari', now(), now() FROM public.customers c ON CONFLICT (customer_id, id) DO NOTHING; then UPDATE public.pos_customers SET name = 'Berari', phone = NULL, deleted_at = NULL, updated_at = now() WHERE id = 'walk-in' and any of the three differs.
  - Local refusals, sqflite_credit_repository.dart: saveCustomer for id 'walk-in' forces phone NULL and deleted_at NULL and throws 'Berari cannot be renamed.' for any name other than 'Berari'; deleteCustomer('walk-in') throws 'Berari cannot be removed.'.
  - Local sale refusal: sqflite_sale_repository.dart saveSaleInTransaction (~589-611, the CR-06 block): if loanMinorUnits > 0 and customerId == 'walk-in' throw Exception('Berari pays in full. Pick a saved customer to leave money on credit.'). (The edit path at ~231-246 already refuses; change its message to the same text.)
  - Server refusals, in the SYNC copy of pos_sync_apply_inventory_base: 'sale' branch (20270121 ~1195): before calling pos_create_sale, compute the loan from rec.payload->'payments' (sum of amount_minor_units where method = 'LOAN'; when the array is empty and payment_method = 'LOAN' use the total) and RAISE 'Berari pays in full. Pick a saved customer to leave money on credit.' when it is > 0 and s->>'customer_id' = 'walk-in'. 'pos_customer' branch (~1473-1520): when rec.entity_id = 'walk-in' and deleted_at is set RAISE 'Berari cannot be removed.'; always store name 'Berari' and phone NULL for 'walk-in' (an older device's name is ignored, not rejected). pos-api: backend/supabase/functions/pos-api/modules/sales/sale_actions.ts (the action that calls pos_create_sale): same loan check before the RPC; pos-api action delete_credit_customer (index.ts:158, credit module): refuse 'walk-in' with 'Berari cannot be removed.'; save_credit_customer (index.ts:157): store phone NULL for 'walk-in' and refuse any name other than 'Berari' with 'Berari cannot be renamed.'.
  - UI: customers_screen.dart: Berari is always row 1 (sort it first), sub-line "Walk-in · cash or bank only", Owes "—", Date added "—" (mockup 12 top). It has no menu at all: no rename, no edit, no remove. In the POS payment step (new_sale_screen) with Berari chosen, the "On credit" field is read-only 0.00 with the caption "Berari pays in full. Cash + bank must cover {total}." and Next stays disabled until cash + bank is at least the total; change is allowed (mockup 12 middle).
  Test: test/features/customers/berari_round5_test.dart (real SQLite): fresh db has 'walk-in' named Berari with customer_no 1 (A10); upgrade from v51 with a row named 'Walk-in Customer' renames it; a row with any other name also becomes Berari; rename refused; restoring an old backup brings Berari back; delete refused; credit sale for walk-in refused with the message; cash sale for walk-in works. SQL: Berari loan via sync refused; Berari delete refused; a synced rename keeps the name Berari.

B2. Names in history follow the customer's CURRENT name.
  Files: frontend/lib/features/sales/history/sale_history_source.dart entryFor (~124-128) and sale_preview_screen.dart (~260-263), item_detail_screen.dart (~1163), core/printing/templates/bulk_order_print.dart (~79).
  Fix: name = current customer row name (customers[sale.customerId]?.name) when the sale has a customerId; else the stored snapshot; else 'Berari'. entryFor already receives the PosCustomer; sale_preview_screen loads it through deps.credit.listCustomers() once (same pattern as entriesFor). Replace every literal 'Walk-in Customer'/'Walk-in customer' in frontend/lib with the current name of 'walk-in' (fallback 'Berari'). Receipts reprinted from history use the same name.

==================================================================
PHASE C: FAKTUR DATA, RULES AND SERVER (follow THE FAKTUR MODEL above)
Before starting this phase, re-read THE FAKTUR MODEL M1–M10.
==================================================================

C1. Rename to "Faktur" (user-facing only, S6).
  - Sidebar entry: "Bulk orders" -> "Faktur sale" in main.dart and app_shell.dart; the screen title "Faktur sale"; sales history label "Faktur"; Reports tab 'Bulk orders' (reports_screen.dart:92) -> 'Faktur' and its texts 'No bulk orders in this period' -> 'No fakturs in this period'; audit texts written from now on say "faktur F-00012" instead of "bulk order …"; error messages in sqflite_bulk_order_repository.dart and the server functions you copy this round say "faktur" ('This customer is not on the bulk-order list.' -> 'This customer is not on the faktur list.', 'A bulk order needs at least one line.' -> 'A faktur needs at least one item.', etc.). Settings / user permission labels for the features bulk_orders and bulk_orders_take (core/auth/features.dart labels only) -> "Faktur sale" and "Faktur: give goods".
  - pos_core bulk_order.dart numberLabel (line 90): 'F-' instead of 'B-' (M1).
  Test: S5 finder updates only.

C2. Local faktur numbers (M1).
  File: sqflite_bulk_order_repository.dart save() create branch (~343-352): 'order_no': null -> (SELECT COALESCE(MAX(order_no), 0) + 1 FROM bulk_orders) read inside the transaction.
  Test: in faktur_flow_round5_test (C4): two fakturs get F-00001 and F-00002.

C3. Cities (like product categories; owner adds, renames, deletes; one city per faktur customer; a customer can be moved).
  pos_core: new entity FakturCity {String id; String name; DateTime createdAt; DateTime updatedAt; DateTime? deletedAt} with fromMap/toMap, next to BulkCustomer in bulk_order.dart; export it. BulkCustomer gets `final String? cityId;`.
  Local (_applyRound5 step C3): CREATE TABLE IF NOT EXISTS faktur_cities (id TEXT PRIMARY KEY, name TEXT NOT NULL, created_by TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT); CREATE UNIQUE INDEX IF NOT EXISTS faktur_cities_live_name ON faktur_cities(lower(name)) WHERE deleted_at IS NULL; ALTER TABLE bulk_customers ADD COLUMN city_id TEXT (guarded).
  Contract BulkOrderRepository (pos_contracts bulk_order_repository.dart) new methods:
    Future<List<FakturCity>> listCities();
    Future<FakturCity> saveCity({String? id, required String name, required String userId});   // owner; create or rename; name trimmed, not empty, unique (case-insensitive) -> 'A city with this name already exists.'
    Future<void> deleteCity(String cityId, {required String userId});   // owner; refused while a live bulk_customers row has this city_id: 'Move this city's customers first.'
    Future<void> moveBulkCustomer(String customerId, {required String cityId, required String userId});   // owner
  addBulkCustomer gets a required named `cityId` (refuse an unknown/deleted city: 'Choose a city.'); refuse 'walk-in': 'Berari cannot be on the faktur list.'. removeBulkCustomer is refused while the customer owes on any faktur or has a faktur that is not finished: 'This customer still has fakturs open or owing.'
  IDs: a city id is a random UUID (cities are created once by the owner; no seeding, so no cross-till duplicate risk).
  Sync: entity 'faktur_city' (SyncEntities.fakturCity, also in the mutable-entity list next to bulkCustomer ~164 and in the sync/index.ts aliases: faktur_cities, faktur_city, fakturCities), one upsert per change of a row (payload {'faktur_city': row}); bulk_customer payload already carries the row so city_id travels with it. Pull: faktur_cities table + bulk_customers.city_id column in the existing bulk_customers pull branch. Exporter/importer: faktur_cities next to bulk_customers.
  Server C3 section: CREATE TABLE public.faktur_cities (customer_id uuid NOT NULL REFERENCES public.customers(id), id text NOT NULL, name text NOT NULL, created_by text NOT NULL, created_at timestamptz NOT NULL, updated_at timestamptz NOT NULL, deleted_at timestamptz, received_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (customer_id, id)); unique live index on (customer_id, lower(name)) WHERE deleted_at IS NULL; RLS on; touch_received_at trigger; the same GRANT/REVOKE lines as bulk_customers (20270121 4802-4827). ALTER TABLE public.bulk_customers ADD COLUMN IF NOT EXISTS city_id text.
  Server SYNC branches: 'faktur_city' (owner only, like 'bulk_customer' at 20270121 1865-1894: upsert newest-wins on updated_at; a tombstone is refused when live bulk_customers rows use the city), rank 3 in the ORDER BY CASE (20270121 ~1095-1122); 'bulk_customer' INSERT/UPDATE also writes city_id = NULLIF(bc->>'city_id','').
  pos-api: modules/bulk_orders/bulk_customers.ts gets listFakturCities, saveFakturCity, deleteFakturCity, moveBulkCustomer (direct table ops like the existing functions there; owner-only list in authorization.ts like save_bulk_customer; feature 'bulk_orders' for list); saveBulkCustomer accepts city_id. Register the 4 actions in index.ts ACTIONS. Cloud repo implements the 4 methods by calling them.
  Test: test/core/bulk_orders/faktur_cities_round5_test.dart (real SQLite): owner creates Jigjiga, renames it, duplicate name refused, cashier refused, delete refused while a customer is in it, move customer then delete works; outbox has faktur_city rows.

C4. Create = sale + stock out; takes move no stock (M2, M3, M4).
  Progress IDs: C4-math (BulkOrderMath.reservedByProduct), C4-local (_applyReserveDelta, save CREATE/EDIT, cancelLines, _takeCore, sync entity registration in Dart), C4-table (local bulk_order_takes rebuild + _onCreate DDL + BulkOrderTake.stockOperationId nullable), C4-server-table (ALTER bulk_order_takes), C4-reserve-core, C4-reserve-web (incl. pos_bulk_order_reserved), C4-take-core, C4-sync (sync/index.ts aliases + SYNC branch 'bulk_order_reserve' + 'bulk_order_take' branch change), C4-api (pos-api take/untake), C4-test (flutter faktur_flow_round5_test cases 1-6), C4-sqltest (round5_test reserve/take cases).
  pos_core BulkOrderMath: add `static Map<String,int> reservedByProduct(BulkOrder order)` = for live lines (deletedAt == null), smallestQtyMilli(line, line.quantityMilliunits − line.cancelledMilliunits) summed per productId; an order with status CANCELLED returns {}.
  Local sqflite_bulk_order_repository.dart:
   - New private `Future<void> _applyReserveDelta(DatabaseExecutor txn, {required String orderId, required Map<String,int> before, required String userId})`: after = reservedByProduct(fresh hydrated order); for each product with delta = after − before != 0 (sorted by productId): one stock_operations row for the whole call (id = uuid, kind 'ADJUSTMENT', status 'POSTED', store_id = order store, notes 'FAKTUR_RESERVE', source_kind 'BULK_ORDER_RESERVE', source_id = orderId, created_by, created_at, posted_at) and per product _posting.applyBalanceDelta(deltaMilliunits: −delta, kind: delta > 0 ? 'ADJUSTMENT_OUT' : 'ADJUSTMENT_IN', quantityMilliunits: |delta|, inboundUnitCostMm: for IN the unit_cost_mm of the order's first live line of that product (else products.avg_cost_mm), seq 0..n). Before an OUT: on_hand < delta -> throw Exception('Only {formatStockBreakdown(onHand)} of {product} in {store}.') (nothing written; the txn rolls back). Then enqueue a NEW sync entity 'bulk_order_reserve' (SyncEntities.bulkOrderReserve), entityId = the operation id, payload = _posting.operationPayload(txn, opId) plus 'order_id': orderId. Enqueue AFTER _enqueueOrder in the same transaction. Register the entity everywhere bulkOrderTake is registered: sync_outbox_entry.dart (constant ~126 and every list that names bulkOrderTake), sync/index.ts entity-name aliases (next to bulk_order_take ~295: bulk_order_reserve, bulkOrderReserves) and pos_sync_apply_inventory_base (C4 SYNC branch).
   - save() CREATE branch: after inserting the lines: stamp checked_at = created_at, checked_by = userId and every line's unit_cost_mm from products.avg_cost_mm (same UPDATE the EDIT branch uses for new lines, ~401-418); then _applyReserveDelta(before: {}). Line price at create for EVERYONE = _bulkLinePrice (remove the `owner ? line.unitPriceMinorUnits :` choice in the create branch only, ~357-366).
   - save() EDIT branch: before = reservedByProduct(stored order) at the top; at the end (before _enqueueOrder) _applyReserveDelta(before). Owner rule: replace `if (wasChecked) await _requireOwner(txn, userId);` (~388) with: if the stored order is released -> _requireOwner. Price on edit: a cashier's line price is always _bulkLinePrice (as now); the owner's incoming price is kept (that is the "Change price" path, D6).
   - cancelLines (~1448-1540): before = reservedByProduct(order) at the top; _applyReserveDelta(before) after the line updates, before the refund block.
   - _takeCore (~1158-1324): delete the inboundCostMm block, the stock check ('Not enough stock in $storeName.'), the stock_operations insert and the applyBalanceDelta call. The take row gets 'stock_operation_id': null. _enqueueTake sends payload {'bulk_order_take': row} with no stock operation. Take rule: a TAKE is allowed when the order is released, OR when the line has a LATER row (Pickups hand over, C9).
   - Table change (_applyRound5 step C4): rebuild bulk_order_takes so stock_operation_id is nullable and kind allows 'LATER': CREATE TABLE bulk_order_takes_new (same columns as local_database.dart 2821-2832, stock_operation_id TEXT NULL, CHECK (kind IN ('TAKE','RETURN','LATER'))); INSERT INTO … SELECT * FROM bulk_order_takes; DROP TABLE bulk_order_takes; ALTER TABLE bulk_order_takes_new RENAME TO bulk_order_takes; recreate index bulk_order_takes_line_id (and any other index on it: grep "ON bulk_order_takes"). Change the _onCreate DDL at 2821 the same way (fresh installs must equal upgraded ones, S9). BulkOrderTake.stockOperationId becomes String?.
  Server C4 section:
   - ALTER TABLE public.bulk_order_takes ALTER COLUMN stock_operation_id DROP NOT NULL; replace its kind CHECK (find the constraint name in 20270118 lines 122-158) with one allowing 'LATER'.
   - New pos_bulk_order_reserve_core(p_customer uuid, p_actor text, p_payload jsonb) RETURNS void (SECURITY DEFINER, search_path ''): requires feature 'bulk_orders' (public.pos_require_feature); v_so := p_payload->'stock_operation'; checks kind ADJUSTMENT, status POSTED, source_kind 'BULK_ORDER_RESERVE', source_id = p_payload->>'order_id', the order exists and store_id matches, every movement's product_id is on a line of that order and its kind is ADJUSTMENT_OUT or ADJUSTMENT_IN; replay guard: IF EXISTS stock_operations with that id THEN RETURN; then PERFORM public.pos_apply_stock_operation(p_customer, v_so->>'id', jsonb_build_object('stock_operation', v_so, 'stocktake_lines', '[]'::jsonb, 'stock_movements', p_payload->'stock_movements'), p_actor). (Same shape as pos_bulk_order_take_core's sync path, 20270121 3714-3743.)
   - New pos_bulk_order_reserve_web(p_customer uuid, p_actor text, p_order_id text, p_before jsonb) RETURNS void: after := per product_id SUM(public.pos_billed_to_smallest(quantity_milliunits − cancelled_milliunits, unit_factor_milliunits)) over live lines of a non-cancelled order; delta per product vs p_before (jsonb object product_id -> bigint); builds ONE operation exactly like take_core's web path (20270121 3744-3770: id gen_random_uuid()::text, source_kind 'BULK_ORDER_RESERVE', source_id p_order_id, notes 'FAKTUR_RESERVE', movements '<op>:<n>' ADJUSTMENT_OUT for delta > 0, ADJUSTMENT_IN with the unit_cost_mm of the order's first live line of that product for delta < 0) and calls pos_apply_stock_operation (its 'Insufficient stock' raise refuses short stock). Helper pos_bulk_order_reserved(p_customer, p_order_id) RETURNS jsonb gives the same per-product map, used for p_before.
   - Copy pos_bulk_order_take_core (20270121 3613-3822): remove the stock part (the v_so block 3714-3770 and the PERFORM pos_apply_stock_operation ~3792); insert the take row with stock_operation_id NULL; allow kind 'LATER' (C9); a TAKE needs released_at IS NOT NULL OR a LATER row on that line; LATER and its rules are in C9; the workers' pay entry stays for TAKE/RETURN only.
   - SYNC copy: new branch 'bulk_order_reserve' (rank 10; defer like 'bulk_order_payment' does when the order has not landed, 20270121 ~1396-1415) -> PERFORM public.pos_bulk_order_reserve_core(p_customer, v_actor_id, rec.payload). The 'bulk_order_take' branch (~1329) no longer requires an inline stock operation.
   - pos-api: the take/untake actions (bulk_order_actions.ts ~20-60) stop sending a stock operation.
  Test: test/core/bulk_orders/faktur_flow_round5_test.dart (real SQLite), one file used by C4-C9:
   (1) create a faktur with sugar 50 kuntal when the store has 124.5 -> on-hand 74.5, checked_at == created_at, line cost stamped, one bulk_order_reserve outbox row; (2) create with sugar 200 -> refused, nothing written (no order row, on-hand unchanged); (3) edit 50 -> 40 -> on-hand +10; (4) release, take 20 -> on-hand unchanged, BULK_LOAD entry written; (5) cancel 10 untaken -> on-hand +10, sale total down; (6) cancel whole order with nothing taken -> on-hand back to the start.
  SQL round5_test: reserve_core applies once (replay no-op); reserve_web refuses short stock; take_core moves no stock.

C5. Edits and cancels (M4, M10).
  Progress IDs: C5-save-create (CREATE branch edits), C5-save-edit (EDIT branch rules), C5-save-web-reserve (v_before + pos_bulk_order_reserve_web call, web path only), C5-cancel-lines.
  Local: covered in C4 (owner after release; stock delta).
  Server: copy pos_bulk_order_save_core (latest: 20270121 4993-5413 with its grants). Edits, by file line of 20270121:
   - CREATE branch (5073-5162): drop the "Only the owner can create a checked…" refusal for checked_at (5076-5079) and instead SET checked_at := COALESCE(v_checked_at, v_created_at), checked_by := COALESCE(checked_by from payload, p_actor) for every create; every line's unit_cost_mm from public.pos_products.avg_cost_mm (the expression the existing check branch at ~5347 uses); line price = public.pos_bulk_line_price(…) for EVERYONE (5145: remove the owner short-cut on create only). Released/cancelled on create stay owner-only.
   - EDIT branch: the "Only the owner can change a checked bulk order" rule (5164-5178) becomes "Only the owner can change a released faktur." when v_existing.released_at IS NOT NULL or a state field changes; an unreleased faktur may be edited by the owner or by a user with 'bulk_orders' (drop "Only the creator can edit an unchecked bulk order", 5180). Delete the 'Mark the order paid first.' rule (5199). Cashier line price stays forced (5261, 5311).
   - Web path only (p_from_sync = false): capture v_before := public.pos_bulk_order_reserved(p_customer, order id) BEFORE any line change (for a create, '{}'), and at the end PERFORM public.pos_bulk_order_reserve_web(p_customer, p_actor, order id, v_before). In the sync path stock comes from the 'bulk_order_reserve' entity, never from save_core.
  Copy pos_bulk_order_cancel_lines (latest: 20270118 1440-1596): capture v_before at the top and call pos_bulk_order_reserve_web at the end (this function is web-only; native cancels sync as a bulk_order save + reserve).

C6. Release does not need payment (M8).
  Local release (~1127-1143): delete the paid_step_at requirement ('Mark the order paid first.'). Server: copy pos_bulk_order_release (20270121 4959-4991) without that check. markPaidStep stays in the code but no screen calls it any more.

C7. Payments split oldest first (M6).
  Progress IDs: C7-schema (local group_id + BulkOrderPayment.groupId + server ALTER), C7-pay-core (server pay_core copy + pos_bulk_order_json if needed), C7-contract (payFaktur on the contract), C7-local (_insertPaymentRow extraction + payFaktur algorithm + audit), C7-server (pos_faktur_pay), C7-api (pos-api 'faktur_pay' + authorization.ts + cloud repo), C7-test (flutter faktur_flow_round5_test payment cases), C7-sqltest (round5_test pos_faktur_pay).
  Local _applyRound5 step C7: ALTER TABLE bulk_order_payments ADD COLUMN group_id TEXT (guarded). BulkOrderPayment gets `final String? groupId` (fromMap/toMap). Server: ALTER TABLE public.bulk_order_payments ADD COLUMN IF NOT EXISTS group_id text; copy pos_bulk_order_pay_core (20270118 1053-1179) and insert group_id = NULLIF(v_pay->>'group_id',''); if pos_bulk_order_json (latest 20270120) lists payment columns explicitly, copy it and add 'group_id'.
  Contract: `Future<String> payFaktur({required String customerId, String? upToOrderId, required int cashMinor, required int bankMinor, required bool full, required String userId});` returns the group id.
  Local algorithm (one transaction, owner only, cash needs the caller's open shift exactly like pay(); reuse pay()'s per-row insert code by extracting it into `_insertPaymentRow(txn, order, method, amount, groupId, userId)`):
   1. due list = the customer's fakturs with status OPEN (not cancelled), balance > 0, ordered by created_at, id; if upToOrderId is set, only fakturs created at or before it (same order).
   2. dueTotal = Σ balance. P = cash + bank. Refuse P <= 0 ('Enter an amount.'); P > dueTotal ('That is more than {dueTotal} owed.'); full and P != dueTotal ('Full payment must be exactly {dueTotal}.'); !full and P == dueTotal is allowed (treat as full).
   3. groupId = uuid. Walk the due list: take = min(remaining P, order balance); split take into cash first (from the remaining cash), then bank; for each non-zero part call _insertPaymentRow with BulkOrderMath.allocate(part, totals) for the items/workers split (same as pay()). Enqueue each payment row (existing _enqueuePayment).
   4. Audit 'FAKTUR_PAYMENT' "Payment PAY-XXXXXX {formatBr(P)} for {customer}: F-00011 39,600.00, F-00012 860,400.00."
  Server: new pos_faktur_pay(p_customer uuid, p_actor text, p_pos_customer_id text, p_up_to_order_id text, p_cash bigint, p_bank bigint, p_full boolean, p_shift_id text, p_group_id text) RETURNS text, same algorithm, each row through public.pos_bulk_order_pay_core with a built payload (id gen_random_uuid()::text). pos-api action 'faktur_pay' (owner-only list in authorization.ts) calls it; cloud repo payFaktur calls the action. Native rows sync one by one as today (bulk_order_payment entity, unchanged branch).
  "Record payment" (customer page, no faktur open) = payFaktur with upToOrderId null.
  Test (faktur_flow_round5_test): F-A total 439,600 paid 400,000; F-B 937,600; payFaktur(upTo: F-B, cash 300,000, bank 600,000, full: false) -> F-A balance 0 (row cash 39,600), F-B gets cash 260,400 + bank 600,000 = 860,400, F-B balance 77,200, all rows share one group id; overpay refused; full with a wrong amount refused; cash without an open shift refused. SQL: pos_faktur_pay same split.

C8. Previous balance (M7).
  pos_core BulkOrderMath, new pure helpers (all with the M7 definitions; "older" = same customerId, not cancelled, (createdAt, id) < (order.createdAt, order.id)):
    static int previousBalance(BulkOrder order, List<BulkOrder> customerOrders)      // Σ older (grandTotal − Σ their PAYMENT−REFUND amounts with createdAt < order.createdAt)
    static int paidTowardPrevious(BulkOrder order, List<BulkOrder> customerOrders)   // Σ older PAYMENT−REFUND amounts with createdAt >= order.createdAt
    static List<BulkOrder> previousWithBalance(BulkOrder order, List<BulkOrder> customerOrders)   // older ones that had a balance at order.createdAt, for the "left from F-00011 (17 Dec)" caption and the print
    static ({int grand, int paid, int remaining}) statement(BulkOrder order, List<BulkOrder> customerOrders)   // grand = own total + previousBalance; paid = own paid + paidTowardPrevious; remaining = grand − paid
  For a NEW faktur (editor before Create) previousBalance = Σ current balances of the customer's open fakturs.
  Test: backend/dart/pos_core/test/bulk_order_math_round5_test.dart: F-A 439,600 with 400,000 paid before F-B exists; F-B 937,600; then a payment of 39,600 to F-A and 860,400 to F-B -> previousBalance(F-B) 39,600, statement(F-B) = (977,200, 900,000, 77,200) and remaining == F-B balance + F-A balance; a cancelled older faktur is ignored.

C9. "Customer takes the rest later" (M9).
  Contract: `Future<void> leaveForPickup({required String orderId, List<String>? lineIds, required String userId});` (owner or 'bulk_orders_take'; order released; for each chosen live line with untaken > 0 insert a take row kind 'LATER' with quantity = untaken, stock_operation_id NULL, created_by; enqueue it as a bulk_order_take; audit). lineIds null = every line with untaken > 0. Refuse when nothing is left: 'Nothing is left to give.'
  pos_core: BulkOrderMath.taken() ignores LATER rows (only TAKE − RETURN, as today); new `static bool isLeftForPickup(BulkOrderLine line, List<BulkOrderTake> takes)` = any LATER row for the line; `static int leftForPickup(line, takes)` = isLeftForPickup ? untaken(line, takes) : 0. BulkOrderMath.fulfilment / BulkOrder.step: Finished when released and every live line has untaken == 0 or isLeftForPickup. New getter BulkOrder.hasPickupLeft = any live line with leftForPickup > 0.
  Server take_core copy (C4): kind 'LATER' needs 'bulk_orders_take' or owner, a released order, qty = current untaken of the line (> 0), inserts the row, no stock, no workers' pay; pos-api action 'bulk_order_leave_for_pickup' loops the lines and calls take_core with kind LATER; cloud repo implements leaveForPickup with it.
  Test (faktur_flow_round5_test): release, give sugar 50, leaveForPickup(null) -> duket and zeyt left for pickup, step Finished, hasPickupLeft true; Pickups hand over (take) of duket 20 -> leftForPickup 0, BULK_LOAD written, stock unchanged.

C10. Faktur debt leaves Customers credit (M5).
  Remove the bulk part, and nothing else, from:
   - sqflite_credit_repository.dart: _bulkDebtSql (54-76) and its use in the debt expression (~86) and the bulkDebtRows block in listCustomerCredits (~135-165). Delete _bulkDebtSql.
   - Server: copy pos_credit_customer_balances (20270121 524-623) without the 'bulk' CTE and its UNION/JOIN (file lines ~574-618: the CTE starting 'bulk AS (', the 'UNION SELECT pos_customer_id FROM bulk' line, the 'LEFT JOIN bulk b' join and the bulk term in the outstanding sum).
   - frontend/lib/core/credit/customer_balances.dart: drop the bulk block (lines 50-73) and the bulkOrders field use; callers keep compiling (pass nothing).
   - customer_credit_screen.dart: drop _bulk, the 'Bulk orders' tab (~611), _bulkEntry, the bulk debts (~163-171) and the bulk branch of _open (~420-430).
   - credit_rounds.dart: CreditDebt.kind stays 'SALE' only in callers; keep the class as is.
   - listBulkCustomers (sqflite_bulk_order_repository.dart ~736-772, and pos-api listBulkCustomers bulk_customers.ts ~13-90): owed = Σ faktur balance of that customer's non-cancelled orders (BulkOrderMath on hydrated orders locally; on the server compute from pos_bulk_order_totals per order or return the orders and let the cloud repo sum); openOrders = fakturs that are not cancelled and not Finished (M8). Both currently use customer credit and status = 'OPEN' — that is the recording's "Owes all customer credit" and stale "Open orders" bug.
   - Deleting a customer (local deleteCustomer, the SYNC 'pos_customer' tombstone branch, pos-api delete_credit_customer) is also refused while they owe on a faktur: 'This customer still owes on faktur. Settle it first.'
  Test: test/core/credit/faktur_not_credit_round5_test.dart (real SQLite): customer with a credit sale 20,000 and a faktur 100,000 unpaid -> customerOutstandingMinorUnits 20,000, listBulkCustomers owed 100,000; a credit repayment 20,000 leaves the faktur balance at 100,000. SQL: pos_credit_customer_balances ignores fakturs.

C11. Fakturs in Sales history (owner: "sales still in sales history as faktur").
  Files: sale_history_source.dart (SaleScreensDeps gets `final BulkOrderRepository? bulkOrders;` wired in both shells where SaleScreensDeps is built), SaleHistorySource.load.
  Fix: load also bulkOrders.list(), keep non-cancelled fakturs whose createdAt is in range, and add one HistoryEntry per faktur: partyName = customer current name, chip 'Faktur' (blue) + payment chip (Paid/Part paid · owes {x}/Not paid), docNo = numberLabel, lines = its live lines (qty + line total) with the workers' price as a last line "Workers' price", total = order grandTotal, filterKeys {'faktur'}, day = created day. Add HistoryFilter('faktur', 'Faktur'). Tap opens the faktur detail (D6). The summary counts a faktur as one sale; "Paid" adds what was paid on it, "Owed" its balance (mockup 10: day check 937,600 + 1,070,000 + 112,000 + 66,000 = 2,185,600 = Paid 2,088,400 + Owed 97,200).
  Test: test/features/sales/sales_history_faktur_round5_test.dart: one sale + one faktur on the same day -> 2 entries, Faktur filter shows 1, summary total = sale total + faktur grand total.

C12. Faktur print (mockup 13).
  File: core/printing/templates/bulk_order_print.dart.
  Layout: shop header (existing), title "FAKTUR", number, date-time; Customer name + phone (no city, no store); items table No. | Item | Qty | Unit price | Total; then Items total, Workers' price, "Previous balance (F-00011)" (the numbers of previousWithBalance, comma separated; the line only when previousBalance > 0), "Grand total … Br" bold (statement.grand), "Paid (cash x · bank y)" (statement.paid split by method), "Remaining" (statement.remaining); signature lines "Received by (customer)" and "Released by". No discount line. Amharic text renders with the bundled NotoSansEthiopic (print_fonts.dart already does; keep).
  Test: none (print layout); make sure the existing print test (grep bulk_order_print in test/) still passes and add one expectation that the text contains 'Previous balance' when a previous balance exists.

==================================================================
PHASE D: FAKTUR SCREENS (mockups 01-06, 12, 13)
Before starting this phase, re-read THE FAKTUR MODEL M1–M10.
==================================================================
Files: frontend/lib/features/bulk_orders/bulk_orders_screen.dart (rewrite the body; keep the class BulkOrdersScreen and its constructor params, add what you need), bulk_order_editor_screen.dart, frontend/lib/features/customers/customers_screen.dart. Owed amounts and counts come from BulkOrderMath on bulkOrders.list() (one load per screen, grouped in memory), never from customer credit.

D1. Level 0: cities (mockup 01).
  AppTopBar "Faktur sale"; TopBarPill "+ City" (owner) -> KitDialog name field -> saveCity; TopBarPill "+ New faktur" -> customer picker over faktur customers (all cities, search) -> D5; MoreMenu: "Refresh". SearchBox "Search city, customer, phone or faktur no." (matches a city name, or a customer/phone/F-number inside it; a match on a customer shows its city). Summary line: "{plural(cities,'city','cities')} · {plural(customers,'customer')}" left, "Owed to you {Σ owed}" right. One card per city: avatar letter, name, "{plural(n,'customer')} · {plural(m,'open faktur')}", right "Owes {x}" (red when > 0). Card ⋮ (owner): Rename, Delete (refused text from C3). Faktur customers without a city (defensive) show under a last card "No city". Tap -> D2.

D2. Level 1: customers of a city (mockup 02).
  AppTopBar "{City}" with back, chip "{plural(n,'customer')}", TopBarPill "+ Add customer" (owner) -> D3, MoreMenu. SearchBox "Search customer or phone". LinesTable: No. | Customer (avatar, name, phone under it) | Number (C-0012) | Open fakturs | Last faktur (formatDayShort or "—") | Owes (red when > 0). Footer SummaryRow "Total owed in {City}". Row ⋮ (owner): "Prices for {name}" (the existing _BulkCustomerPricesScreen), "Move to another city" (KitSelect of cities -> moveBulkCustomer), "Remove from faktur" (removeBulkCustomer; its refusal text from C3). Tap row -> D4.

D3. Add customer to faktur (mockup 03).
  KitDialog "Add customer to faktur": City (KitSelect, default = the current city), Customer = core/pickers/customer_type_ahead.dart over creditRepository.listCustomers() WITHOUT 'walk-in'; a customer already on the faktur list shows disabled with "Already in {city}"; last option '+ New customer "{typed}"' opens the existing customer form that customers_screen.dart uses for "+ New customer" (it saves in Customers) and then selects the new customer. Buttons Cancel / Add -> addBulkCustomer(customerId, cityId).

D4. Level 2: one customer's faktur page (mockup 04).
  AppTopBar "{name}" with sub-title line "{phone} · {C-number} · {City}"; TopBarPill print icon (prints the newest faktur, C12), TopBarPill "Record payment" (owner, only when owes > 0) -> the D6 payment dialog with upToOrderId null, TopBarPill "+ New faktur" -> D5; MoreMenu "Prices for {name}" (owner), "Move to another city" (owner), "Remove from faktur" (owner).
  KPI row (KpiLetterTile x3): "Owes" (red) with caption "from F-00012" (numbers of fakturs with balance > 0); "Open fakturs" with caption "not finished yet"; "Last payment" amount with caption "{day} · PAY-XXXXXX". No "Bought (all time)" tile.
  Below: the G0 day layout with this customer's fakturs (one entry per faktur: chips Faktur + payment chip + step chip, lines, Workers' price line, total) and payments (one entry per group_id: "Payment PAY-XXXXXX", lines "Cash {x}", "Bank {y}", one line per faktur it cleared "Cleared F-00011 (oldest first)" / "Paid toward F-00012", total = sum). Left day cards: "Faktur {Σ fakturs that day} Paid {Σ payments that day}" and "Owes after: {balance at the end of that day}" (= Σ totals created up to that day end − Σ payments up to that day end). Tapping a faktur entry -> D6; a payment entry -> a HistoryPreviewScaffold with the same lines.

D5. New faktur / edit (mockup 05). File bulk_order_editor_screen.dart.
  Header card: Customer (avatar, name, "{City} · {C-number}", fixed, not changeable), From store (KitSelect; EMPTY by default; items cannot be searched until a store is chosen: hint "Choose a store first."), Date (today, read-only).
  Items table: No. | Item (name + grey "{stock} in {store}" caption; red "Only {stock} in {store}" when short, A3) | Unit (selector; changing it re-reads price and workers' price) | Qty (EMPTY, hint 0, A2) | Unit price (read-only text for everyone, from _bulkLinePrice rules; no lock icon) | Total | ×. Last row: search "Scan barcode or type item name, code or SKU".
  Totals card: Items total; Workers' price with the grey breakdown line "sugar 50 × 30 · duket 20 × 30 · zeyt 100 × 5"; Previous balance (only when > 0) with caption "left from F-00011 (17 Dec)"; Grand total "{x} Br" bold.
  Bottom: primary "Create faktur" (disabled with the reason while any line has qty 0/empty, is short, or no store), grey caption "Creating records the sale and reserves the stock.". On success: showResult ok "Faktur F-00012 created" and open D6 for it.
  Remove from this screen: the customer picker, the price editing on create, the "Stock is short / Save anyway" confirm, the below-cost confirm for create (prices are fixed; the owner's Change price in D6 keeps the Round 4 C5 below-cost confirm), every "Mark paid" step button.
  Test: widget test test/features/bulk_orders/faktur_editor_round5_test.dart: qty field starts empty; price cell is not editable for the owner on create; Create disabled until qty > 0; totals show 935,000 / 2,600 / 39,600 / 977,200 for the mockup lines with one older faktur owing 39,600.

D6. Faktur detail (mockup 06) and Mark paid (mockup 06 right).
  Same screen in view mode for an existing faktur. Top bar "Faktur F-00012" + payment chip (Paid / Part paid / Not paid) + print + ⋮.
  Header: Customer + City, From store, Date + time. Items table: No. | Item (caption "Reserved · {given} of {qty} given" while not all given, "Given ✓" when done, "Left for pickup" when LATER) | Qty | Unit price | Total | ⋯.
  Line ⋯: owner: "Change price" (KitDialog price field, below-cost confirm, then save() with that line's new price), "Cancel untaken…" (QtyStepper up to untaken -> cancelLines); before release also "Edit quantity" for owner or cashier (save()).
  Totals: Items total, Workers' price, Previous balance (when > 0), Grand total, Paid, Left to pay (C8 statement).
  Steps card (vertical): Created "Sale recorded · stock reserved · {time}"; Released "Owner lets the warehouse give"; Loading "{given} of {n} items given"; Finished "All given, or the rest left for pickup".
  Bottom buttons: "Mark paid" (owner; whenever Left to pay > 0, at ANY step, again later to pay more) and "Release" (owner; while not released). 3-dot: Print, Remove release (owner, while nothing given), Cancel faktur (owner, while nothing given; asks refund method when money was paid, existing flow).
  Mark paid dialog: title "Mark paid", sub "F-00012 · {customer}"; SummaryRow "To pay (incl. previous balance)" = due total (C7 step 1 with upToOrderId = this faktur); AppSegmented Full | Partial; Cash and Bank fields EMPTY with hint 0.00 and "All cash"/"All bank" shortcuts; live rows "Paying now {cash+bank}" and "Stays owed (carried to the next faktur) {due − paying}" (Partial only); Save payment -> payFaktur(customerId, upToOrderId: this id, cash, bank, full) ; errors through showResult. Full requires cash + bank == due (Save disabled otherwise with the reason "Cash + bank must equal {due}.").
  Test: in faktur_editor_round5_test: the dialog's Full mode disables Save until cash + bank == due.

D7. Customers list shows the faktur tag (mockup 12 top).
  customers_screen.dart: for a customer on the faktur list the sub-line becomes "{phone} · Faktur · {City}". Their "Owes" stays customer credit only (C10). Berari rules in B1.

==================================================================
PHASE E: WAREHOUSE (mockups 07, 08)
Before starting this phase, re-read THE FAKTUR MODEL M1–M10.
==================================================================
File: frontend/lib/features/warehouse/warehouse_screen.dart.

E1. Pills "Orders" | "Faktur"; no "Given today".
  - Remove _doneToday, its loading block in refresh() (the `done` lists and `doneItems`), the "Given today" pill (533-534) and its empty text. Pills: AppPillItem('Orders', count: open picklists) and AppPillItem('Faktur', count: fakturs to give). Orders shows only picklist cards; Faktur shows only faktur cards; never mixed. The top chip counts both. History stays in the ⋮ (already there, 317 _openHistory).
  - Faktur list = released, not cancelled fakturs that are not Finished (M8), oldest first. Card (mockup 07): avatar, "{customer}" with "{City} · {store}" under it, docNo F-number, time "{day} · {time}", one line per live line "{item} {qty}" with "{given} given" on the right, chips: step ("Released" / "Loading") and "{plural(left,'item')} left".
  - SearchBox "Search customer, faktur no. or item" above the list (filters the selected pill).
  - _loadBulkGive: keep, but filter by the new Finished rule and skip lines left for pickup when counting what is left.

E2. Faktur give detail (mockup 08). Class _BulkGiveDetail.
  - Header KPIs: Customer, City, Store, "Items given" "{given lines} of {lines}".
  - Table No. | Item (sub: 'Done ✓' / '{qty} left' via A15 / 'Left for pickup') | Ordered | Given | Left | [Give] | ⋯. Give opens the existing quantity sheet (starts at 0) and calls take() (moves no stock now, C4).
  - Bottom button "Customer takes the rest later" (owner or bulk_orders_take; only while some line has untaken > 0 and is not left for pickup) -> confirmAction(title: 'Customer takes the rest later', message: 'Leave {item qty, item qty} for pickup?', confirmLabel: 'Leave for pickup') -> leaveForPickup(orderId). Line ⋯ "Leave this for pickup" -> leaveForPickup(orderId, [lineId]). After either, the faktur may become Finished and leaves the list.
  - Keep the ⋮ as it is (Give all, Print list).

E3. Warehouse history (⋮ -> History, warehouse_history_screen.dart) also lists faktur gives: add one entry per faktur per day it had TAKE rows (party = customer, docNo = F-number, lines = the items given that day with qty, chip "Faktur"), next to the picklist entries, filter key 'faktur' (HistoryFilter('faktur','Faktur')). It uses the G0 layout automatically.
  Test: test/features/warehouse/warehouse_round5_test.dart (pump with real SQLite): one picklist + one released faktur -> Orders pill shows 1 card, Faktur pill shows 1 card; after leaveForPickup the Faktur pill shows 0.

==================================================================
PHASE F: PICKUPS (mockup 09)
Before starting this phase, re-read THE FAKTUR MODEL M1–M10.
==================================================================
File: frontend/lib/features/pickups/pickups_screen.dart. PickupsScreen gets `final BulkOrderRepository? bulkOrders;` (wire it in BOTH shells where PickupsScreen is built).

F1. Pills "Normal" | "Faktur"; "Done" moves to ⋮ -> History.
  - Normal = today's waiting list (listWaiting()), unchanged cards and detail.
  - Faktur = fakturs with hasPickupLeft (C9), one card per faktur: customer name ›, "F-00012 · {City}", "{plural(n,'item')} left · since {day of the first LATER row}". Oldest first.
  - Top bar chip "{plural(customers,'customer')} waiting" (distinct customers over both pills). SearchBox "Customer, faktur no. or item".
  - The old "Done" pill (222-223) is removed; ⋮ "History" opens a HistoryScreen (G0) with a PickupHistorySource: entries = listDone() sales (as the old Done cards) + faktur pickup hand-overs (TAKE rows on lines that have a LATER row, grouped per faktur per day). Filters Normal / Faktur.

F2. Faktur pickup detail (mockup 09 right).
  Header: customer name, "{phone} · {City}", print icon. Card: "F-00012 left {date-time of LATER} · {store}". Table Item | Bought | Given | Left | Hand over now (QtyStepper from 0 to Left). Buttons "All" (fills every stepper with its Left) and "Hand over" (owner or bulk_orders_take; one take() per line with qty > 0, in one go; showResult "Handed over"). History card under it: "● Given by warehouse: sugar 50 kuntal {date-time} · {user}" for TAKE rows, "● Left for pickup: duket 20, zeyt 100 {date-time}" for LATER rows.
  Test: test/features/pickups/pickups_round5_test.dart (real SQLite): a faktur with duket left for pickup shows under Faktur, not Normal; hand over 20 -> the card disappears; History lists the hand-over.

==================================================================
PHASE G: EVERY HISTORY = THE REGISTER HISTORY LAYOUT (mockups 10, 11)
==================================================================
Owner: "in register screen only they have day choosing … all should be like this". Template: frontend/lib/features/register/register_history_screen.dart lines 140-205 (wide >= 900: a 330 px left ListView of day cards + Expanded right panel; narrow: list of day cards, tap pushes the day as its own screen) and RegisterDayCard (212-305).

G0. The engine.
  - New widget frontend/lib/core/history/history_day_layout.dart: `class HistoryDayLayout extends StatefulWidget { final List<HistoryEntry> entries; final HistorySummary Function(List<HistoryEntry>) summarize; final List<HistoryFilter> filters; final Future<void> Function(HistoryEntry) onOpen; final String emptyText; final String searchHint; final String? initialFilterKey; }`.
    Wide (>= 900): left column 330 px: one HistoryDayCard per day that has entries (newest first): title formatDayShort(day) with "Today · " / "Yesterday · " prefix and weekday ("Today · Mon 21 Dec"), line 2 = "{summary.items[0].label} · {summary.items[1].valueText}" (e.g. "4 sales · 2,185,600.00"), line 3 (grey, optional) = the remaining summary items joined " · " (e.g. "Paid 2,088,400 · Owed 97,200"); the selected card has the primary border like RegisterDayCard; the first day is selected on load. Right panel: title formatHistoryDay(day), the filter pills (AppPillBar "All n" + one per filter with its count for that day), SearchBox "Search this day", then that day's HistoryCards in ONE column (max width 720), newest first.
    Narrow (< 900): the day cards only (with a › chevron); tap pushes a screen with AppTopBar "{Mon 21 Dec}" + chip "{summary.items[0].label}", the pills, and the one-column cards (mockup 11).
  - frontend/lib/core/history/history_screen.dart: keep its constructor and HistorySource API; build() keeps AppTopBar (title, actions, PeriodButton, moreItems). Its default period becomes "This month" when initialPeriod is null. Replace the body (the search row, pills, summary line and the 2-column Wrap in _buildBody, lines ~196-335) with HistoryDayLayout(entries: _entries, summarize: widget.source.summarize, filters: widget.source.filters, onOpen: _open, emptyText, searchHint, initialFilterKey). filterRequest keeps working (it selects the pill).
  - Every HistorySource.summarize must return as items[0] the count ("4 sales") and items[1] the total; check sale_history_source, purchased_screen (already "{n} purchases", "Total"), warehouse_history_screen, sales_by_day_screen, register_screen's source and the new ones below; reorder their items if needed.
  Test: test/core/history/history_day_layout_test.dart: 3 entries on 2 days at 1000 px width -> 2 day cards, the newest selected, right panel shows its 2 cards in one column; at 400 px tapping a day pushes the day screen.

G1. Screens moved onto the layout (each gets a HistorySource or uses HistoryDayLayout directly):
  - Already HistoryScreen (no work beyond G0): Sales history, Purchased, Warehouse history, Sales by day, Register's own history list.
  - Faktur customer page: D4 (HistoryDayLayout under the KPIs).
  - Pickups history: F1.
  - Customer credit page (customer_credit_screen.dart): the history cards under the tiles become a HistoryDayLayout; the tabs All / Credit sales / Repayments become its filters (keys 'sale', 'repayment'); the "History" tab (closed rounds) stays as it is.
  - Audit log (audit_log_screen.dart): AuditHistorySource: one entry per audit row, partyName = user name, docNo = the action label already shown, partySub = the details text, time = created_at, no total; filters = the existing action-type filters if the screen has them. Keep the screen's back button (A5).
  - Item stock history (item_detail_screen.dart, the ledger table ~1150-1170): replace the table with HistoryDayLayout; one entry per ledger row: partyName = partner (customer current name / Berari / store name), docNo = kind label (_kindLabel), one line "{qty}" with the signed quantity, time = occurredAt.
  The Register screen's own Register history (register_history_screen.dart) is the template and stays as it is (only A11/A12 text).

==================================================================
PHASE H: AMHARIC EVERYWHERE
==================================================================
Owner: every input and every screen must accept and show Amharic. Verified: the app font is Outfit only (app_design.dart 215-216 fontBody/fontData = 'Outfit'); pubspec declares only the Outfit family; `fontFamilyFallback` appears nowhere in frontend/lib, so Ethiopic characters depend on whatever the OS has (boxes on the owner's PC). The Ethiopic TTFs are already bundled for printing: frontend/assets/print_fonts/NotoSansEthiopic-Regular.ttf and NotoSansEthiopic-Bold.ttf (assets: - assets/print_fonts/ in pubspec). No input filters letters except the reorder number field (product_wizard_v2.dart:1622, digits only, correct).

H1. Font fallback.
  - frontend/pubspec.yaml fonts: add
      - family: NotoSansEthiopic
        fonts:
          - asset: assets/print_fonts/NotoSansEthiopic-Regular.ttf
            weight: 400
          - asset: assets/print_fonts/NotoSansEthiopic-Bold.ttf
            weight: 700
    (The files stay where they are; being listed under assets: too only means they are bundled twice. Accepted.)
  - app_design.dart: add `static const List<String> fontFallback = ['NotoSansEthiopic'];` next to fontBody and add `fontFamilyFallback: fontFallback` to every TextStyle the class builds (body, data, every type* getter, ~219-300).
  - app_theme.dart ThemeData (~97): add `fontFamilyFallback: AppDesign.fontFallback`; textTheme `.apply(fontFamily: _font, …)` -> also pass `fontFamilyFallback: AppDesign.fontFallback` if your Flutter version's TextTheme.apply has it, otherwise map each style with copyWith(fontFamilyFallback:); the appBar title style (~119), chipTheme labelStyle (~247) and navigationBar label (~269) get it too. Grep `TextStyle(` with `fontFamily: AppDesign.font` inside frontend/lib/core/theme/ui_kit/ and add the fallback there too (inputs: KitTextField, SearchBox, QtyStepper).
  - Searches: every search box lowercases with toLowerCase(); Ethiopic has no case, so matching already works. No change.
  Test: test/core/theme/amharic_font_test.dart: pump MaterialApp(theme: the app theme) with a KitTextField and a Text('ሰሚር አሊ'); the effective TextStyle (DefaultTextStyle.of / the EditableText style) has fontFamilyFallback containing 'NotoSansEthiopic'; entering 'ሰሚር' into the KitTextField keeps the exact text in the controller.

==================================================================
PHASE I: NUMBERS MUST AGREE EVERYWHERE (owner: "flawless")
==================================================================
I1. One scripted day, every screen's numbers checked against each other.
  Test: test/core/reconcile_round5_test.dart (real SQLite, one open shift starting with 0 cash, all on one day, prices: sugar 8,500/kuntal workers 30, duket 15,000/kuntal workers 30, zeyt 2,100/carton workers 5, plenty of stock):
   1. Berari cash sale: sugar 16 kuntal at 7,000 = 112,000 cash.
   2. "aymen 2" sale 70,000: cash 50,000 + credit 20,000. Then a repayment 20,000 cash from aymen 2.
   3. "Aymen Tahir" (faktur customer, city Jigjiga) credit sale 10,000 fully on credit.
   4. F-1 for Aymen Tahir: sugar 20 -> items 170,000, workers 600, total 170,600. payFaktur(upTo F-1, cash 150,000, partial).
   5. F-2 for Aymen Tahir: sugar 50 + duket 20 + zeyt 100 -> items 935,000, workers 2,600, own total 937,600; previousBalance 20,600; statement grand 958,200.
   6. payFaktur(upTo F-2, cash 300,000, bank 600,000, partial) -> F-1 +20,600 cash (balance 0), F-2 cash 279,400 + bank 600,000 (balance 58,200).
   7. Release F-2, give sugar 50, leave the rest for pickup, pay workers 1,500 cash (BULK_LOAD 1,500 from the give).
  Expect exactly:
   - Dashboard (getDashboardStats today): revenue 1,297,000 (112,000 + 70,000 + 10,000 + 170,000 + 935,000; workers' price is not revenue), sales_count 5, cash_revenue 612,000 (162,000 sale cash + 450,000 faktur cash), bank_revenue 600,000.
   - Register day: cashSales 162,000, creditRepaymentsCash 20,000, bulkOrderCash 450,000, workersPaid 1,500, drawerEnd = 630,500, reconciles == true.
   - Customers: aymen 2 outstanding 0; Aymen Tahir outstanding 10,000 (no faktur in it); Berari not in credit.
   - Faktur: listBulkCustomers Aymen Tahir owed 58,200, open fakturs 1 (F-1 was never released, so it is not Finished; F-2 is Finished by M8 because its rest was left for pickup); statement(F-2) = (958,200, 900,000, 58,200); F-1 balance 0.
   - Faktur report today: itemsTotal 1,105,000, unpaid 58,200.
   - Sales history today: 5 entries; summary Total 1,300,200 = Paid 1,212,000 + Owed 88,200 (Owed = 20,000 + 10,000 loans + 58,200 faktur balance).
   - Stock: sugar on-hand = start − 16 − 20 − 50; the give and the pickup leave do not change it; duket/zeyt down by 20/100 at F-2 create.
   - Workers' pay balance after paying 1,500 = 0 (only the sugar 50 give accrued: 50 × 30).
  If any number differs, the code is wrong, not the test: fix the code and say which in the report.

I2. Web parity check of the same numbers: extend backend/supabase/tests/round5_test.sql with the faktur part of I1 (steps 4-6 through pos_bulk_order_save_core web path and pos_faktur_pay) asserting the same F-1/F-2 balances, pos_sales_totals revenue 1,105,000 for the faktur part alone, and pos_credit_customer_balances not containing the faktur debt.

==================================================================
DOCS (only these)
==================================================================
docs/DATABASE.md (v52 steps), backend/supabase/migrations/README.md (20270122 objects), docs/architecture/feature-ownership.md (faktur_cities, bulk_order_reserve entity, Berari rule: fixed name, never renamed or deleted), docs/CLOUD_SYNC.md (new entities faktur_city, bulk_order_reserve; take kind LATER), docs/architecture/verification-history.md (the final results). CLAUDE.md and .claude/rules/*.md: schemaVersion 52.

== FINAL REPORT (max 45 lines) ==
The final report is docs/tasks/ROUND5-REPORT-TEMPLATE.md, filled phase by phase (S7). Its last block holds the totals below. Your final message (max 45 lines) = that Final block + every item line that is not "done"; the owner reads the full file for the rest.
Round 5 report
- Items: one line per ID: done / partial (why) / skipped (why)
- Schema: v52 steps added (list); server: 20270122 objects added or replaced (list)
- Tests: flutter analyze --fatal-infos (exit code); flutter test per chunk X passed / Y skipped / Z failed (exact); pos_core / pos_local_engine dart test counts; deno check result; SQL suites N/N
- I1 numbers: every expected value matched (yes/no; if no, which code you fixed)
- Old tests changed (file: why, one line each)
- Files deleted
- Anything the owner must check by hand
```
