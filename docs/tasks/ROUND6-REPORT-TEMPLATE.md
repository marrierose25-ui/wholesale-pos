# Round 6 report

Fill one phase block at the END of that phase (S7). Edit in place. Status is one of: done / partial (why) / skipped (why). Exact counts only. Keep each line short.

## Phase A
Status: done | flutter analyze --fatal-infos exit: 0
Tests run (passed/failed)
- schema_characterization_test.dart: 11/0
- round6_upgrade_test.dart, round5_upgrade_test.dart, round3_migration_test.dart,
  shop_profile_migration_test.dart, stock_operations_ui_test.dart,
  inventory_ui_test.dart, pos_inventory_sale_test.dart: 55/1 combined
- pos_inventory_sale_test.dart refresh retry: 1/0
- tablet_layout_test.dart phone drawer: 1/0
- generate_demo_seed_test.dart: 1/0
- round6_test.sql: 1/0; scratch PostgreSQL 17 cold replay: 59 migrations
- A1: done
- A2: done
- A3: done
- A4: done
- A5: done
- A-fix1: done (preserve unchosen store; refresh chosen store or fall back)
- A-fix2: done (retain cart and list on refresh failure)
- A-fix3: done (center badge text)
- A-fix4: done (silent tab refresh)
- A-fix5: done (missing keys preserve rest moved; null clears it)
Files touched: local database, pull applier, sync index, Round 6 migration and SQL test,
CI, both shells, sales and inventory screens, focused tests and snapshots,
demo seed, version guidance, database documentation and Round 6 progress.
Old tests changed or deleted (file: why): round5_upgrade_test.dart (seed);
round3_migration_test.dart and shop_profile_migration_test.dart (version);
stock_operations_ui_test.dart (default unit).
Not done or not sure: Purchase void sync writes remain for Phase H.

## Phase B
Status: done | flutter analyze --fatal-infos exit: 0
Tests run (passed/failed)
- money_utils_round6_test.dart: 1/0
- round6_quick_widgets_test.dart: 2/0; pos_inventory_sale_test.dart: 15/0
- tablet_layout_test.dart: 4/0; workers_pay_round5_test.dart: 2/0
- item_history_round5_test.dart: 3/0; faktur_editor_round5_test.dart: 3/0
- pos_inventory_stock_test.dart (Round 6 stock creation): 1/0
- B1: done (hide zero cents, retain fractional amounts)
- B2: done (keep item results above keyboard)
- B3: done (start give field empty)
- B4: done (show workers' pay entry details)
- B5: done (require unit choice for multiple units)
- B6: done (assign uncategorized items to Others)
- B7: done (simplify sold-item history list)
Files touched: money utilities, sales and inventory widgets, workers' pay repositories,
product and stock actions, category helper, focused tests.
Old tests changed or deleted (file: why): item_history_round5_test.dart (list expectations);
faktur_editor_round5_test.dart (stock fixture and unit selection).
Not done or not sure: live cloud behavior not exercised; four changed TypeScript files passed deno check.

## Phase B fixes
Status: done | flutter analyze --fatal-infos exit: 0
- B-fix1: done (shared raw balance window and purchase edit rows).
- B-fix2: done (responsive workers pay dialog and document numbers).
- B-fix3: done (scoped, paginated reads and 1,200-entry test).
- B-fix4: done (unit selection, Others and category deletion).
- B-fix5: done (money text expectations updated).
Selected Flutter files, passed/failed. Latest full-file results with corrected failures verified by targeted reruns.
- app_logger_test.dart: 7/0; backup_purchasing_test.dart: 5/0; berari_round5_test.dart: 6/0
- bulk_order_pull_test.dart: 3/0; bulk_order_repository_test.dart: 13/0; cash_history_day_detail_test.dart: 3/0
- cloud_repositories_test.dart: 41/0; cost_foundation_test.dart: 13/0; credit_repository_test.dart: 2/0
- customer_tiles_round5_test.dart: 1/0; dashboard_redesign_test.dart: 4/0; data_kit_test.dart: 21/0
- direct_purchase_test.dart: 18/0; downgrade_protection_test.dart: 3/0; faktur_customer_page_round5_test.dart: 4/0
- faktur_editor_round5_test.dart: 3/0; historical_fixture_migration_test.dart: 38/0; history_card_test.dart: 1/0
- history_screen_test.dart: 7/0; inventory_two_device_test.dart: 11/0; inventory_ui_test.dart: 23/0
- item_detail_price_test.dart: 11/0; migration_test.dart: 18/0; mixed_tender_label_test.dart: 8/0
- money_utils_test.dart: 12/0; monthly_report_test.dart: 2/0; new_purchase_screen_test.dart: 17/0
- pickup_repository_test.dart: 11/0; pickups_screen_test.dart: 10/0; pos_inventory_sale_test.dart: 15/0
- pre_migration_backup_test.dart: 4/0; print_widgets_test.dart: 5/0; product_image_backup_test.dart: 4/0
- purchase_edit_test.dart: 4/0; purchased_screen_test.dart: 20/0; reconcile_round5_test.dart: 6/0
- register_day_round4_test.dart: 2/0; register_day_test.dart: 3/0; reporting_pnl_test.dart: 12/0
- reports_redesign_test.dart: 3/0; reports_round4_test.dart: 2/0; round3_widget_assertions_test.dart: 13/0
- round5_upgrade_test.dart: 1/0; round6_upgrade_test.dart: 1/0; round6_workers_window_test.dart: 3/0
- sale_edit_repository_test.dart: 4/0; sales_by_day_loan_test.dart: 1/0; sales_by_day_phone_test.dart: 2/0
- sales_payment_methods_test.dart: 4/0; sales_screen_phone_test.dart: 1/0; screen_matrix_extra_test.dart: 279/0
- stock_ledger_repair_fixture_test.dart: 17/0; supabase_sync_backend_test.dart: 8/0; sync_master_data_test.dart: 16/0
- sync_outbox_test.dart: 15/0; void_refund_flow_test.dart: 3/0; void_sale_test.dart: 5/0
- warehouse_layout_smoke_test.dart: 12/0; workers_pay_pill_test.dart: 6/0; workers_pay_round5_test.dart: 2/0
- workers_pay_test.dart: 3/0
- Workers pay TypeScript and router tests: 47/0; deno check passed.
Files touched: workers pay repositories and widgets, category and inventory flows, tests and schema snapshots.
Old tests changed or deleted (file: why): money text expectations updated across listed files; historical schema snapshots refreshed for v53.
Not done or not sure: live cloud behavior not exercised.

## Phase C
Status: done | flutter analyze --fatal-infos exit: 0
Tests run (passed/failed)
- Flutter selected files: 792/0 across 61 files, latest results including targeted retries.
- TypeScript router and workers pay: 47/0; deno check passed.
- Dart core: 49/0; scratch PostgreSQL Round 6 SQL: 1/0.
- C1: done (loan labels and friendly errors).
- C2: done (unpaid faktur remainder excluded from loan totals and filters).
- C3: done (removed credit screens and actions; retained tables, sync, import, export and void refunds).
- C4: done (customer editing, number and fixed customer badges).
- C5: done (local, API and sync deletion checks for open fakturs; fixed customers protected).
- C6: done (purchased screen payment filters, labels and print updated).
Files touched: customer and sales screens, reports and printing, credit repositories and API, sync and Round 6 migration, tests and docs.
Old tests changed or deleted (file: why): bulk_debt_round4_test.dart, faktur_not_credit_round5_test.dart, credit_repayment_shift_test.dart and credit_rounds_test.dart removed with obsolete actions; customer_tiles_round5_test.dart and reconcile_round5_test.dart updated for retained behavior.
Not done or not sure: live cloud behavior not exercised; SQL tested on scratch PostgreSQL.

## Phase C fixes
Status: done | flutter analyze --fatal-infos exit: 0
Tests run (passed/failed)
- berari_round5_test.dart: 6/0
- router_test.ts: 47/0; full Deno Edge suites: 172/0
- round6_test.sql: 1/0; SQL suites: 36/0 (plus cold replay 1/0, 59 migrations)
- C-fix1: done (pickupRepository on Dashboard/Register/SalesByDay in both shells, Warehouse swapLauncher, old pickups destination/_pickupsKey/removeWhere deleted, Done PickupHistoryCard restored with error handling).
- C-fix2: done (grey Fixed chip on Berari and Home/Giveaway; distinct fixed-customer messages in local/API/SQL and tests; SQL rename RAISE removed so older names are ignored on sync).
- C-fix3: done (CLOUD_SYNC.md and feature-ownership.md list only retained credit actions and the open-faktur delete rule; pickup refund permission docs updated).
Files touched: main.dart, app_shell.dart, pickups_screen.dart, customers_screen.dart,
sqflite_credit_repository.dart, credit_actions.ts, 20270123000000_round6.sql,
router_test.ts, berari_round5_test.dart, round5_test.sql, credit_guards_test.sql,
CLOUD_SYNC.md, feature-ownership.md.
Old tests changed or deleted (file: why): berari_round5_test.dart and router_test.ts (distinct Berari and Home/Giveaway messages); round5_test.sql (open faktur error text); credit_guards_test.sql (loan no longer blocks owner delete; fixture restored for later assertions); collect_later_test.sql (cashier with pickups may cancel, LOAN limited by sale headroom).
Not done or not sure: live cloud behavior not exercised; SQL tested on scratch PostgreSQL 17.

## Phase D
Status: done | flutter analyze --fatal-infos exit: 0 | tests run this phase (passed/failed)
- 7 requested folders combined: 117 passed, 0 skipped, 0 failed.
- By folder (passed/failed): warehouse 26/0; pickups 17/0; customers 6/0; sales 35/0; register 19/0; reports 7/0; dashboard 7/0.
- Per-file (passed/failed): warehouse_give_round4_test.dart 5/0; warehouse_layout_smoke_test.dart 12/0; warehouse_round5_test.dart 3/0; warehouse_round6_d7_test.dart 6/0.
- pickups_round5_test.dart 4/0; pickups_screen_test.dart 13/0; berari_round5_test.dart 6/0.
- dashboard_redesign_test.dart 4/0; sales_by_day_loan_test.dart 1/0; sales_by_day_phone_test.dart 2/0.
- sales files: mixed_tender_label_test.dart 8/0; pos_inventory_sale_test.dart 15/0; sale_dialog_small_screen_test.dart 2/0; sales_history_faktur_round5_test.dart 1/0; sales_payment_methods_test.dart 4/0; sales_screen_phone_test.dart 1/0; same_item_two_units_test.dart 1/0; void_refund_flow_test.dart 4/0.
- register files: cash_history_day_detail_test.dart 3/0; cash_movement_photo_test.dart 4/0; register_day_round4_test.dart 2/0; register_screen_phone_test.dart 2/0; workers_pay_pill_test.dart 6/0; workers_pay_round5_test.dart 2/0.
- reports files: reports_redesign_test.dart 3/0; reports_round4_test.dart 2/0; round6_d6_refund_totals_test.dart 2/0.
- Additional focused tests (passed/failed): pickup_repository_test.dart 12/0; round6_dashboard_pickups_test.dart 2/0 (native and web shells); round3_widget_assertions_test.dart and tablet_layout_test.dart passed in the 31/0 combined targeted run.
- SQL: round6_test.sql 1/0; cold replay 59 migrations OK; run_sql_suites.sh 36 passed, 0 failed.
- Deno: 172 passed, 0 failed across licensing + pos-api + sync; router_test.ts 47/0; deno check (3 entry points) passed; deno fmt --check passed.
- flutter analyze --fatal-infos: exit 0, No issues found.
- D1: done (menu order Dashboard, POS, Register, Faktur sale, Warehouse, Inventory, Purchased, Customers, Reports, Settings by add order; pickups destination gone; dashboard/POS pickup shortcuts open Warehouse on ቀሪ እቃ).
- D2: done (Warehouse Orders / ቀሪ እቃ segmented option; ቀሪ እቃ is embedded Pickups body with no own app bar; only-pickups users do not load picklists).
- D3: done (user-facing name ቀሪ እቃ; History removed on waiting and faktur ቀሪ እቃ details; Off the loan label; Done history kept).
- D4: done (remaining Pickup/Pickups/collect-later/rest-later strings and audit chip renamed; grep re-checked).
- D5: done (Refund what remains for every 'pickups' user; quantity, Refund value, Cash/Bank/Off the loan radio choices; loan text and pre-pick when refund fits; Swap stays owner-only; cashier SQL/local refunds tested).
- D6: done (salePaidBy restored; salePaidByAfterRefunds used for display/sum only; Reports Sales, inventory chart, monthly loader, local/web cashier tables and history net refunds; 20,000/4,000 scenario verified).
- D7: done (Faktur city rows, "‹ City" + count, back/search rules, last-faktur return to cities, No city fallback, flat-list fallback when cities fail; tested at 1280 and 400 px in both options; bulk_orders_take city/customer read permissions).
Files touched: main.dart, app_shell.dart, warehouse_screen.dart, pickups_screen.dart,
customers_screen.dart, new_sale_screen.dart, sale_history_source.dart,
sale_preview_screen.dart, reports_screen.dart, monthly_report_loader.dart,
friendly_error.dart, audit_log_screen.dart, sale.dart, pickup_repository.dart
(contract, local and cloud), sqflite_* repositories, credit_actions.ts,
authorization.ts (D5 already in place), 20270123000000_round6.sql,
round6_test.sql, collect_later_test.sql, round5_test.sql, credit_guards_test.sql,
router_test.ts, focused Flutter tests, CLOUD_SYNC.md, feature-ownership.md.
(deno fmt also normalized whitespace in 5 earlier modified TypeScript files.)
Old tests changed or deleted (file: why): pickups_screen_test.dart (Refund what remains menu/dialog, cashier refund visibility); pickups_round5_test.dart (Orders pill, cities drill-down, D3 history removed, D4 wording); warehouse_round5_test.dart (cities drill-down, Send to ቀሪ እቃ labels, Warehouse history menu); warehouse_give_round4_test.dart and warehouse_layout_smoke_test.dart (city row and menu labels); reports_round4_test.dart and round3_widget_assertions_test.dart (ቀሪ እቃ report tab); pickup_repository_test.dart (D5 loan headroom and cashier refund rules, non-owner swap/no-tick refusals); SQL tests above for C5/D5 rules. No scenarios deleted or assertions weakened without a Round 6 rule reason.
Not done or not sure: live cloud deployment not exercised (cloud paths covered by Deno/router and contract mapping); SQL verified on scratch PostgreSQL 17 (container pg17-replay).

## Phase E
Status: done; verification passed | flutter analyze --fatal-infos: exit 0, No issues found
- E1-dart: done (faktur totals and allocation derived from its own payments).
- E1-sql: done (totals, JSON and payment core in Round 6 migration).
- E1-users: done (reports and API use derived totals).
- E2-local: done (stored discount switch and front balance, preserve manual prices).
- E2-server: done (save core preserves synced prices).
- E2-price: done (product discount price and unit pricing).
- E3-local: done (release, archive and rest-moved rules).
- E3-server: done (server state and permission checks).
- E3-api: done (authorization and actions updated).
- E4: done (payFaktur for one faktur, old payment actions removed).
- E5: done (discount price carried through product editing and rebuilding).
- E6-local: done (transactional cancellation and refund).
- E6-server: done (cancel and refund rules in SQL).
- E6-ui: done (refund choices and quantity controls).
- E7-city: done (city and customer lists omit owed totals).
- E7-customer: done (single open faktur opens directly, customer page for other cases).
- E7-editor: done (discount, front balance and state actions).
- E7-history: done (archive and cancelled history).
- E8: done (own totals and customer deletion checks).
- E9-actor: done (stored grants selected by outbox actor).
- E9-batch: done (split batches at conflicting actors).
- E9-core: done (sync-specific core rules, four cases in one apply).
Files touched: bulk order domain, contracts, local and cloud repositories, POS API and authorization, sync service and actor grant store, Round 6 SQL and tests, bulk order and pickup screens, inventory product and screens, reports, and API, sync and ownership documentation. See workspace diff for full paths.
Old tests changed or deleted: bulk_order_step_test.dart now checks the release and fulfilment steps. Removed the paid-step-only release gate test and replaced previous-balance and statement tests with per-faktur checks. Removed tests for per-customer prices and obsolete repayment methods; migrated payment tests to payFaktur.
Not done or not sure: no production access or live sync was run. An initial concurrent run failed; isolated reruns passed after the pickup test wait was adjusted.
Tests: flutter analyze --no-pub --fatal-infos 0; pos_core 90 passed / 0 failed / 0 skipped; Deno 172 passed / 0 failed; deno check passed for three entry points; isolated PostgreSQL 17 Round 6 SQL replay passed, including four sync scenarios.
Flutter folder results (passed / failed / skipped): bulk_orders 13/0/0, customers 6/0/0, warehouse 26/0/0, pickups 17/0/0, inventory 76/0/0, reports 7/0/0, sales 35/0/0, shell 3/0/0, database 123/0/0, sync 202/0/0. The initial concurrent pickup run had 16 passed and 1 failed; isolated reruns of pickups, database, shell and sync passed.

## Phase E fixes
Status: done
- E-fix1, E-fix2: done (every record type pushed from the tablet and applied by the server: round6_offline_week_test.dart + round6_test.sql)
- E-fix3: done, no own test | E-fix4: done, no own test
- E-fix5: done | E-fix6: done | E-fix7: done, no own test | E-fix8: done, screens without own test
- E-fix9: done | E-fix10: done | E-fix11: done (found: a cancelled quantity stayed in the item profit table; fixed on the tablet and the server)

## Phase F
Status: done
- F1: done | F2: done | F3: done (rendered prints compared with mockups 17 and 18)
Not done or not sure: paper print with Amharic

## Phase G
Status: done
- G1: done | G2: done | G3: done | G4: done

## Phase H
Status: done
- H1: done | H2: done | H3: done | H4: done
Not done or not sure: a purchase order fully received before its first push is refused by the server (no screen creates purchase orders)

## Phase I
Status: done
- I1: done (reconcile_round6_test.dart replaces reconcile_round5_test.dart)
- I2: done through I3 (the same day on the server; not a second time through the web functions)
- I3: done (round6_day.json replayed twice in round6_test.sql)

## Old tests changed in this part (file: why)
- router_test.ts: action list has the purchase void actions; insert_sale has a price
- pos_inventory_test.ts (two tests): a price, because only Home/Giveaway may cost nothing
- round3_test.sql register day: an edited sale's cash change was counted twice
- reconcile_round5_test.dart: replaced by reconcile_round6_test.dart
- purchased_screen_test.dart, new_purchase_screen_test.dart: fakes know the new void methods
- pickups_round5_test.dart: a user with only Pickups now sees fakturs that have ቀሪ እቃ (E6)
- faktur_customer_page_round5_test.dart: card layout of mockup 11

## Real problems the new tests found (all fixed)
1. Cash paid on a faktur on a tablet never reached the server.
2. Edited sales from a tablet were always refused.
3. A pickups cashier's faktur refund was sent before its faktur.
4. Edits, void requests and pickups in a new store were refused for good instead of waiting.
5. The Register counted an edited sale's cash change twice.
6. Item profit still counted cancelled goods in the quantity.

## Docs
Done: DATABASE.md, CLOUD_SYNC.md, api/pos-api.md, api-action-inventory.md, feature-ownership.md, migrations/README.md, verification-history.md, version numbers.

## Final
- Schema: v53 (docs/DATABASE.md, "Schema v53"); server 20270123000000_round6.sql (migrations/README.md)
- flutter analyze --fatal-infos exit: 0
- flutter test: 1,696 passed, 1 skipped, 0 failed (core 948, features 717, the rest 31)
- dart test: pos_core 90/0, pos_contracts 1/0; deno check: ok; deno test: 172/0; deno fmt --check: ok; SQL suites: 36/36
- I1: every number matched: yes
- I3: the tablet's own outbox applied through pos_sync_apply on an empty local server
- Items not done: own tests for E-fix3, 4, 7 and 8
- What the owner must check by hand: paper print with Amharic, POS store change on the tablet
