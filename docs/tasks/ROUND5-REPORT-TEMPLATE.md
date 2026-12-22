# Round 5 report

Fill one phase block at the END of that phase (S7). Edit in place. Status is one of: done / partial (why) / skipped (why). Keep each line short.

## Phase A
Status: done | flutter analyze --fatal-infos exit: 0 | tests run this phase: faktur_workers_price_test.dart: 2/0; purchase_edit_round5_test.dart: 1/0; customer_tiles_round5_test.dart: 2/0; credit_rounds_test.dart (pos_core): 3/0; workers_pay_round5_test.dart: 1/0; purchased_count_round5_test.dart: 1/0; faktur_totals_round5_test.dart: 1/0
- A1: done — workers_price_minor_units in local searchProducts + pos-api search_products select/map; unit change re-reads workers price
- A2: done — qty fields empty with hint 0; "Enter a quantity for {item}."; QtyStepper hint
- A3: done — red "Only {stock} in {store}" caption, Create/Save/Next disabled; "Stock is short/Save anyway" removed; edit limit = on-hand + order reserve
- A4: done — local + server pos_purchase_edit_core self-check verifies before+delta=after and >=0 (SQL case pending in round5_test.sql)
- A5: done — showBack: canPop() on Audit log and Users
- A6: done — all-time COMPLETED debts, loanCancelCredits (contract/local/cloud/pos-api), refund rows as refunded events, period filters cards only, tiles + check line
- A7: done — DP-/F- readable notes (local + server copy), UUID notes rendered as references in workers' pay dialog
- A8: done — empty amount hint 0.00, All shortcut, grey "Only the owner can pay workers." for non-owners
- A9: done — purchase history pages all pages and filters by parsed time
- A10: done — local customer_no assignment in saveCustomer txn + _applyRound5 numbering (walk-in first); schema v52; docs bumped; v51 fixture/snapshot deferred to end-of-round pass
- A11: done — core/utils/plural.dart applied across screens
- A12: done — Register history Money in/Money out, cash ins/cash outs, "Faktur payments (cash)"
- A13: done — one date style via date_formatter.dart (formatAddisDate/DateTime), all named hand-made splits replaced, custom period labels "17 Dec–19 Dec"
- A14: done — local dashboard/trend/product summary include faktur once + faktur payments in cash/bank; server pos_sales_totals double-count fixed, pos_revenue_trend and pos_product_summary updated (SQL case pending in round5_test.sql; Reports Sales pill skipped: tab lists no sale rows)
- A15: done — warehouse faktur detail caption uses _qty(left, unitLabel)
Files touched: backend/dart/pos_local_engine/lib/src/repositories/{sqflite_inventory_repository,sqflite_direct_purchase_repository,sqflite_bulk_order_repository,sqflite_credit_repository,sqflite_reporting_repository}.dart; backend/dart/pos_local_engine/lib/src/database/local_database.dart; backend/dart/pos_core/lib/src/modules/credit/credit_rounds.dart; backend/dart/pos_contracts/lib/src/repositories/credit_repository.dart; backend/dart/pos_cloud_engine/lib/src/repositories/credit/cloud_credit_repository.dart; backend/supabase/functions/pos-api/{index.ts,shared/authorization.ts,modules/inventory/inventory_actions.ts,modules/credit/credit_actions.ts,modules/credit/index.ts}; backend/supabase/migrations/20270122000000_round5.sql; frontend/lib/core/theme/ui_kit/form_kit.dart; frontend/lib/core/utils/{date_formatter,plural}.dart; frontend/lib/core/credit/customer_balances.dart; frontend/lib/core/theme/{app_design,data_kit/period}.dart; frontend/lib/core/printing/monthly_report_loader.dart; frontend/lib/features/{bulk_orders/bulk_order_editor_screen,credit/customer_credit_screen,sales/new_sale_screen,audit/audit_log_screen,users/user_management_screen,register/register_kit,register/register_history_screen,register/register_screen,inventory/purchased_screen,inventory/item_detail_screen,customers/customers_screen,reports/reports_screen,dashboard/dashboard_screen,warehouse/warehouse_screen,warehouse/warehouse_shared,pickups/pickups_screen,sales/history/sale_history_source}.dart; docs/{DATABASE.md,../CLAUDE.md}, .claude/rules/*.md; new tests: faktur_workers_price_test, purchase_edit_round5_test, customer_tiles_round5_test, workers_pay_round5_test, purchased_count_round5_test, faktur_totals_round5_test, pos_core credit_rounds_test added case; test helper sale_fixtures.dart (loanCancelCredits on fake)
Old tests changed (file: why): none (shared fake extended with loanCancelCredits)

## Phase B
Status: done | flutter analyze --fatal-infos exit: 0 | tests run this phase: berari_round5_test.dart: 4/0; customer_tiles_round5_test.dart (re-run): 2/0
- B1: done — local B1 seed/rename step first in _applyRound5; walkInCustomerName 'Berari'; credit repo forces phone NULL + refuses delete; sale repo refuses walk-in credit (create + edit); server B1 seed section; SYNC sale/pos_customer branches; pos-api sale/credit checks; customers list Berari first/sub-line/Owes —/Date —, credit page menu only Rename (owner), editor hides phone; POS Berari read-only 0.00 On credit + caption + cash+bank covers total gate (change allowed) (SQL cases pending in round5_test.sql)
- B2: done — saleCustomerName helper (current row name → snapshot → Berari) in history/preview/receipt; literals replaced in item detail, stock ops, bulk order print, sale receipt
Files touched: backend/dart/pos_local_engine/lib/src/database/local_database.dart; backend/dart/pos_local_engine/lib/src/repositories/{sqflite_credit_repository,sqflite_sale_repository}.dart; backend/supabase/functions/pos-api/modules/{sales/sale_actions,credit/credit_actions}.ts; backend/supabase/migrations/20270122000000_round5.sql (B1 seed + SYNC copy); frontend/lib/features/sales/new_sale_screen.dart; frontend/lib/features/customers/customers_screen.dart; frontend/lib/features/credit/customer_credit_screen.dart; frontend/lib/features/sales/history/{sale_history_source,sale_preview_screen}.dart; frontend/lib/core/printing/templates/{sale_receipt_print,bulk_order_print}.dart; frontend/lib/features/inventory/{item_detail_screen,stock_operations_screen}.dart; new test test/features/customers/berari_round5_test.dart
Old tests changed (file: why): customer_tiles_round5_test.dart (A10 upgrade test uses the seeded Berari row instead of inserting walk-in)

## Phase C
Status: done | flutter analyze --fatal-infos exit: 0 | tests run this phase: pos_core 92 passed, 0 skipped, 0 failed; Phase C Flutter tests 21 passed, 0 skipped, 0 failed; S5 updated Flutter tests 34 passed, 0 skipped, 0 failed; round5_test.sql passed; SQL suites 34 passed, 1 failed (request2_licensing/concurrency.sh assertions ALL PASSED, shell rm hook exited nonzero)
- C1: done — user-facing Faktur labels (sidebar, title, sales history, reports tab, audit, errors, feature labels), F- numberLabel
- C2: done — local order_no = MAX(order_no)+1 in create transaction; test in C4 faktur_flow
- C3: done — FakturCity entity, cities CRUD (owner, unique live name, delete guard), bulk_customers.city_id, sync/exporter/importer, pos-api, SQL sync cases in round5_test.sql; faktur_cities_round5_test 3/0
- C4-math: done — BulkOrderMath.reservedByProduct; taken ignores LATER
- C4-local: done — _applyReserveDelta, CREATE/EDIT/cancelLines, _takeCore no stock, _enqueueTake, sync entity
- C4-table: done — local bulk_order_takes rebuild + _onCreate DDL, nullable stock_operation_id, LATER, triggers recreated
- C4-server-table: done — ALTER bulk_order_takes stock_operation_id DROP NOT NULL, kind IN LATER
- C4-reserve-core: done — pos_bulk_order_reserve_core with replay guard
- C4-reserve-web: done — pos_bulk_order_reserved + pos_bulk_order_reserve_web (short stock refused)
- C4-take-core: done — take_core moves no stock, LATER allowed, A7 note format; line_taken ignores LATER
- C4-sync: done — sync/index.ts aliases + bulk_order_reserve branch + take branch no inline stock
- C4-api: done — take/untake send no stock operation
- C4-test: done — faktur_flow_round5_test cases 1-6 = 9 passed, 0 skipped, 0 failed (whole file)
- C4-sqltest: done — round5_test.sql reserve_core replay, reserve_web short refusal, take moves no stock, cancel returns stock
- C5-save-create: done — server save_core CREATE stamps checked_at/cost, forced price, web reserve
- C5-save-edit: done — server EDIT released-only for non-owner, no paid-step gate, cashier price forced
- C5-save-web-reserve: done — v_before captured, pos_bulk_order_reserve_web on web path only
- C5-cancel-lines: done — server copy with v_before + reserve_web
- C6: done — release needs no paid step locally/server; old Round 3 release guard trigger dropped
- C7-schema: done — local group_id + BulkOrderPayment.groupId; server ALTER in round5.sql
- C7-pay-core: done — pos_bulk_order_pay_core inserts group_id; pos_bulk_order_json carries group_id
- C7-contract: done — payFaktur on BulkOrderRepository
- C7-local: done — _insertPaymentRow extraction + payFaktur oldest-first split + FAKTUR_PAYMENT audit
- C7-server: done — pos_faktur_pay
- C7-api: done — pos-api faktur_pay + authorization.ts owner-only + cloud repo payFaktur
- C7-test: done — faktur_flow_round5_test payment cases 7-8
- C7-sqltest: done — round5_test.sql pos_faktur_pay oldest-first split + overpay/full refusals
- C8: done — BulkOrderMath previousBalance/paidTowardPrevious/previousWithBalance/statement; bulk_order_math_round5_test 1/0
- C9: done — isLeftForPickup/leftForPickup, fulfilment/step Finished, hasPickupLeft, local leaveForPickup, server take_core LATER, pos-api bulk_order_leave_for_pickup + authorization, cloud repo; faktur_flow_round5_test case 9
- C10: done — faktur debt removed from Customers credit local/server, listBulkCustomers owed/openOrders from fakturs, delete customer faktur guard local + sync + pos-api; SQL case in round5_test.sql; faktur_not_credit_round5_test 1/0
- C11: done — SaleScreensDeps.bulkOrders wired in both shells (nativeBackend order fixed), SaleHistorySource.load/fakturEntry/summarize/open, HistoryFilter('faktur'); sales_history_faktur_round5_test 1/0
- C12: done — FAKTUR print layout, M7 previous balance/paid split/remaining, print_templates_test Previous balance expectation
Files touched: backend/dart/pos_core/lib/src/modules/bulk_orders/domain/{bulk_order_math,entities/bulk_order}.dart; backend/dart/pos_contracts/lib/src/repositories/bulk_order_repository.dart; backend/dart/pos_contracts/lib/src/sync/sync_outbox_entry.dart; backend/dart/pos_local_engine/lib/src/{database/local_database,repositories/sqflite_bulk_order_repository,repositories/sqflite_credit_repository,sync/sync_outbox,sync/sync_pull_applier,utils/data_exporter,utils/data_importer}.dart; backend/dart/pos_cloud_engine/lib/src/repositories/{bulk_orders/cloud_bulk_order_repository,credit/cloud_credit_repository}.dart; backend/supabase/migrations/20270122000000_round5.sql; backend/supabase/functions/pos-api/{index.ts,shared/authorization.ts,modules/bulk_orders/bulk_customers.ts,modules/bulk_orders/bulk_order_actions.ts}; backend/supabase/functions/sync/index.ts; backend/supabase/tests/round5_test.sql; .github/workflows/ci.yml; frontend/lib/main.dart; frontend/lib/app_shell.dart; frontend/lib/core/{auth/features,credit/customer_balances,printing/templates/bulk_order_print}.dart; frontend/lib/features/{bulk_orders/bulk_orders_screen,bulk_orders/bulk_order_editor_screen,credit/customer_credit_screen,customers/customers_screen,reports/reports_screen,sales/history/sale_history_source,sales/history/sale_preview_screen,warehouse/warehouse_screen}.dart; new tests: faktur_cities_round5_test, faktur_flow_round5_test, faktur_not_credit_round5_test, sales_history_faktur_round5_test, bulk_order_math_round5_test; print_templates_test case added
Old tests changed (file: why): round3_test.sql (C6 release without paid step, guard removed); round4_test.sql (C1 label, C4 create reserve stock, C5 create checked/owner price, C6 release); bulk_orders_test.sql (C1/C4/C5/C6/C10 changed behavior); pos_core bulk_order_math_test.dart (C1 F- prefix); Flutter S5 finders/assertions in bulk_round4_test, bulk_debt_round4_test, bulk_orders_screen_test, warehouse_give_round4_test, round3_widget_assertions_test, sale_fixtures

## Phase D
Status: done | flutter analyze --fatal-infos exit: 0 | tests run this phase: Phase D/related frontend set 366 passed, 0 skipped, 0 failed; faktur_editor_round5_test.dart 2 passed, 0 skipped, 0 failed
- D1: done — Faktur sale cities screen with + City / + New faktur / Refresh, search, summary, cards and owner rename/delete
- D2: done — city customer table, Add customer, Prices/Move/Remove row actions, total owed footer
- D3: done — Add customer to faktur dialog, city select, CustomerTypeAhead without walk-in, disabled Already in city, new customer flow
- D4: done — customer faktur page with payment chip, KPIs, day cards, faktur/payment histories, print newest, Record payment, New faktur
- D5: done — create editor with fixed customer, store gate, empty qty, read-only price, M7 totals, Create faktur caption
- D6: done — detail view statuses, Change price/Cancel untaken/Edit quantity, M7 totals, steps, Mark paid Full/Partial, Release, Remove release, Cancel faktur
- D7: done — customers list shows "{phone} · Faktur · {City}", credit Owes unchanged
Files touched: frontend/lib/features/bulk_orders/{bulk_orders_screen,bulk_order_editor_screen}.dart; frontend/lib/features/customers/customers_screen.dart; frontend/lib/core/pickers/customer_type_ahead.dart; new test test/features/bulk_orders/faktur_editor_round5_test.dart
Old tests changed (file: why): bulk_orders_screen_test.dart (D1/D6 labels and menu rules); warehouse_layout_smoke_test.dart (A11 plural "1 item left")

### Phase D fixes (D-fix1..D-fix10)
Status: done | flutter analyze --fatal-infos exit: 0 | tests run by the architect on a Linux copy (Flutter 3.47.7, TZ Africa/Nairobi)
- test/features: 694 passed, 0 failed
- test/core: 895 passed, 1 skipped, 20 failed (all 20 need the v52 schema snapshots, planned for the end of the round)
- backend/dart/pos_core: 92 passed
- SQL suites on local PostgreSQL 17: 35 passed, 0 failed (request2_licensing/concurrency.sh included)
Old tests changed (file: why):
- Berari rename or seeded Berari row (B1): sales_payment_methods, cash_history_day_detail, credit_repository, credit_repayment_shift, bulk_orders_migration, direct_purchase, pos_inventory_stock, shop_profile_repository, demo_data_isolation, sale_payments, transaction_rollback, sync_outbox, sync_master_data, sync_outbox_backoff, sync_push_batching, sync_recovery, sync_pull
- Faktur model M2/M3/M5/M8: bulk_order_repository, bulk_order_release_gate, round3_end_to_end
- Phase A texts, dates and totals: pickups_screen, cash_history_day_detail (Money in/out), date_formatter, data_kit, purchase_edit, report_repository (A14)
- Version 52: round3_migration, shop_profile_migration
- purchased_screen: "This week" test only passed on weekends (older than Round 5)

### Phase B change (owner decision Dec 22): Berari's name is fixed
Status: done | flutter analyze --fatal-infos exit: 0 | tests run by the architect on a Linux copy
- App: Berari's page has no menu, so no rename, edit or remove
- Local: saveCustomer refuses another name ('Berari cannot be renamed.'); the v52 upgrade and every JSON restore end with a live row named Berari (LocalDatabase.ensureBerari)
- Server: the B1 seed fixes name, phone and deleted_at; the sync branch always stores 'Berari'; pos-api refuses another name (deno check not run)
- berari_round5_test.dart: 7 passed; test/core + test/features: 1592 passed, 1 skipped, 20 failed (the same v52 snapshot tests); SQL suites: 35 passed, 0 failed

## Phase E
Status: done | flutter analyze --fatal-infos exit: 0 | tests run this phase: warehouse_round5_test.dart 1 passed / 0 failed
- E1: Separate Orders/Faktur pills, search, city/store cards and pickup-aware filtering.
- E2: Give detail with item counts, quantity giving and line/order leave-for-pickup actions.
- E3: Daily TAKE history entries and Faktur filter.
Files touched: frontend/lib/features/warehouse/warehouse_screen.dart, frontend/lib/features/warehouse/warehouse_history_screen.dart, frontend/test/features/warehouse/warehouse_round5_test.dart, docs/tasks/ROUND5-PROGRESS.md, docs/tasks/ROUND5-REPORT-TEMPLATE.md
Old tests changed (file: why): none.
Verification: Initial test attempts were 0 passed / 1 failed each. The final test remounts the queue after writing LATER and passed. Analysis initially exited 1 with two issues; after fixing them it exited 0.

### E fixes
Status: done | warehouse suite 19 passed / 0 failed
- E-fix1: Hide fully cancelled lines.
- E-fix2: Derive step labels and include the faktur number in the detail title.
- E-fix3: Show the phone-row completion or pickup status.
- E-fix4: Include units and exclude pickup hand-overs from warehouse history.
- E-fix5: Update Faktur wording.
- E-fix6: Add SQLite coverage for cancellation and hand-over history.
Files touched: frontend/lib/features/warehouse/warehouse_screen.dart, frontend/lib/features/warehouse/warehouse_history_screen.dart, frontend/test/features/warehouse/warehouse_round5_test.dart, frontend/test/features/warehouse/warehouse_give_round4_test.dart, frontend/test/features/warehouse/warehouse_layout_smoke_test.dart
Old tests changed: warehouse_give_round4_test.dart (3 tests, Faktur navigation and labels), warehouse_layout_smoke_test.dart (3 tests, pill labels).

## Phase F
Status: done | flutter analyze --fatal-infos exit: 0 | combined warehouse and pickups tests: 30 passed / 0 failed
- F1: Normal/Faktur queues, search, history and both shell connections.
- F2: Faktur hand-over detail, print, quantity controls and timestamped history.
Files touched: frontend/lib/features/pickups/pickups_screen.dart, frontend/lib/main.dart, frontend/lib/app_shell.dart, frontend/test/features/pickups/pickups_round5_test.dart, frontend/test/features/pickups/pickups_screen_test.dart
Old tests changed: pickups_screen_test.dart (menu navigation, pill labels and history finders).
Verification: SQLite pickup test confirms 30 warehouse, 20 pickup. Initial runs exposed a callback type error, outdated menu finders and a timing-sensitive navigation assertion. Final suites passed. Analysis initially reported three brace infos, corrected on the successful run.

### F fixes
Status: done | flutter analyze --fatal-infos exit: 0 | pickups, warehouse, bulk_orders, core/repositories, collect_later, screen matrices, architecture: 844 passed / 0 failed; SQL suites 35 passed / 0 failed
- F-fix1: Done by the architect. Screens only skip faktur calls the server would refuse; authorization.ts untouched.
- F-fix2–3: Pickup-only detail lines and nonempty header parts.
- F-fix4: Worker name added to the model, local read and SQL JSON.
- F-fix5: Combined newest-first history.
- F-fix6: Date cutoff wired through local, cloud and API paths.
- F-fix7–8: Reload failure clears busy state and typed quantities. Pills precede search.
Files touched: pickups_screen.dart, pickup_repository.dart, sqflite_pickup_repository.dart, cloud_pickup_repository.dart, bulk_order.dart, sqflite_bulk_order_repository.dart, pickup_actions.ts, 20270122000000_round5.sql, pickups_screen_test.dart, warehouse_screen.dart, warehouse_history_screen.dart, pickups_round5_test.dart, warehouse_round5_test.dart, pickup_repository_test.dart, progress and report documents.
Old tests changed: pickups_screen_test.dart, updated the listDone signature; no Faktur pill without a faktur repository (F-fix1).
Verification pending: deno check of pos-api (not available).

## Phase G
Status: done | flutter analyze --fatal-infos exit: 0 | test/features, test/core/history, architecture, shell and widget tests: 743 passed / 0 failed
- G0: Shared day layout, embedded mode, selection and reactive phone day implemented. New layout tests 2 passed / 0 failed.
- G1: Credit activity, item stock history and audit log moved. Audit log and the fixes listed in ROUND5-PROGRESS.md were done by the architect.
Files touched: frontend/lib/core/history/history.dart, history_day_layout.dart, history_screen.dart; frontend/lib/features/warehouse/warehouse_history_screen.dart; frontend/lib/features/pickups/pickups_screen.dart; frontend/lib/features/credit/customer_credit_screen.dart; frontend/lib/features/inventory/item_detail_screen.dart; frontend/test/core/history/history_day_layout_test.dart and the old tests below.
Old tests changed (file: why):
- test/core/history/history_screen_test.dart: select days and check the single-column panel and day-scoped pills.
- test/features/pickups/pickups_screen_test.dart: select last month and open the sale day.
- test/features/warehouse/warehouse_layout_smoke_test.dart: select last month and open the day; locate the displayed total in its summary.
- test/features/inventory/purchased_screen_test.dart: select days and locate the day search field.
- test/features/dashboard/sales_by_day_phone_test.dart: open the day and locate day-scoped totals.
- test/features/dashboard/sales_by_day_loan_test.dart: open the day and locate the cash and credit amounts.
- test/features/round3_widget_assertions_test.dart: seed one audit entry and open its day, because the pills are inside a day.
New tests: test/features/audit/audit_log_round5_test.dart, test/features/inventory/item_history_round5_test.dart, one case in customer_tiles_round5_test.dart.

## Phase H
Status: DONE (by the architect) | flutter analyze --fatal-infos exit: 0 | tests run this phase: test/features, test/core/history, test/core/theme, test/architecture_test.dart: 762 passed / 0 failed
- H1: done. Theme-wide fallback to the bundled NotoSansEthiopic; no other TextStyle needed a change.
- History cards: quantities and amounts moved to the right edge (mockup 10).
Files touched: frontend/pubspec.yaml, app_design.dart, app_theme.dart, history_card.dart, new amharic_font_test.dart and history_card_test.dart
Old tests changed (file: why): none

## Phase I
Status: done (by the architect) | flutter analyze --fatal-infos exit: 0 | tests run this phase: see Final
- I1: done. frontend/test/core/reconcile_round5_test.dart, 6 passed. Every number of the spec matched, no code had to change. Also checked: Reports (profit, per day, per item, trend) and the whole day again after voiding a sale and cancelling a paid faktur with a cash refund.
- I2: done. The faktur part of the same day in backend/supabase/tests/round5_test.sql gives the same numbers on the server.
- v52 snapshots: done. fresh_v52.json added, 19 v*_post.json refreshed (only the Round 5 tables differ), new round5_upgrade_test.dart (a v51 database ends in the same shape as a new install and keeps its rows).
- pos-api tests: 2 were outdated (Round 5 actions missing from the list, the faktur check on delete not mocked); fixed, and 2 new tests (delete refused while a faktur is owed, Berari fixed).
- deno fmt: 6 function files re-formatted (spacing only), because CI refuses unformatted files.
- Demo seed: regenerated at v52.
Files touched: the tests above, test/fixtures/database/snapshots, docs/demo/demo_seed.json, docs/DATABASE.md, docs/CLOUD_SYNC.md, docs/architecture/feature-ownership.md, docs/architecture/verification-history.md, backend/supabase/migrations/README.md
Old tests changed (file: why): schema_characterization_test.dart (48 tables, faktur_cities); historical_fixture_migration_test.dart (the upgrade queues Berari once); router_test.ts (see above)

## Final (fill once, after S3)
- Schema v52 steps added: Berari seed, customer numbers, faktur_cities + bulk_customers.city_id, bulk_order_takes rebuild (LATER, nullable stock_operation_id), bulk_order_payments.group_id
- Server 20270122 objects added/replaced: listed in backend/supabase/migrations/README.md
- flutter analyze --fatal-infos exit code: 0
- flutter test, whole suite in one run (without sync_matrix_live_test.dart, never run): 1672 passed / 1 skipped / 0 failed
- dart test: pos_core 92 passed / 0 failed; the other packages have no tests of their own
- deno check pos-api, sync, licensing index.ts: exit 0 (npm copies of supabase-js and noble/curves instead of esm.sh); deno test: 170 passed / 0 failed
- SQL suites (run_sql_suites.sh): 35/35
- flutter build web --release -t lib/main_web.dart: built
- I1 numbers all matched (yes/no; if no, which code you fixed): yes
- Files deleted: none
- Owner must check by hand: Windows and Android release builds, a real printer (faktur, pickup slip, credit statement), Amharic typing on the PC, a staging run of migration 20270122 before production, sync between two real devices
