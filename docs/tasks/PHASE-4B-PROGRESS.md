# Phase 4B progress

Started from the existing uncommitted Phase 4B diff. Items are recorded only after their targeted verification passes.

## Item 1 — UP-6 customer ordering

DONE. Changed local and web customer list ordering to case-insensitive name then id, and added the same deterministic tie-breaker to the screen sort. Targeted verification: `flutter analyze --fatal-infos` passed with 0 issues. Files: `sqflite_credit_repository.dart`, `credit_actions.ts`, `customers_screen.dart`. Open: no item-1-specific work.

## Item 2 — UP-7 Customers table

DONE. Replaced customer cards with a horizontally scrollable table containing No., Name and phone, Date added, and Owes; rows remain tappable. Later CN-1 replaced No. with the customer number. Targeted verification: `flutter analyze --fatal-infos` passed with 0 issues. File: `customers_screen.dart`.

## Item 3 — UP-3 item Profit And Loss

DONE. Added reporting-repository wiring, cost-gated Profit And Loss tab, period control, KPI tiles, and daily profit table; updated the existing UI assertion for the specified hidden-tab behavior. Targeted verification: 1 focused widget test passed; `flutter analyze --fatal-infos` passed with 0 issues. Files: `item_detail_screen.dart`, `inventory_screen_new.dart`, `app_shell.dart`, `main.dart`, `inventory_ui_test.dart`. Open: per-day quantity needs a contract extension if exact item quantity (rather than a placeholder) is required.

Follow-up fix: removed the unsupported daily Qty column while retaining the Qty sold KPI. Verification: item-detail price suite 8 passed; analyzer passed with 0 issues.

## Item 4 — UP-4 popup styles

DONE for the specified menus: item-details Actions and PeriodButton now use `showAnchoredPanel`/`AnchoredOptionsPanel`. Targeted verification: item-detail price suite 8 passed; `flutter analyze --fatal-infos` passed with 0 issues. Files: `item_detail_screen.dart`, `period_button.dart`. Audit: remaining `showDialog` calls are confirmations/forms; native proof-photo camera/gallery sheets remain native; item-detail custom date pickers remain native Cupertino date pickers.

## Item 5 — UP-9 history pages

DONE. Restored the old day-list / chip flows for sales-by-day, purchased, register history, cash history, warehouse history, finance person, credit history, and audit log; all list screens use the shared `HistoryTable`. Register history shows shifts and opens `RegisterDayScreen`. Targeted verification: `flutter analyze --fatal-infos` clean; 26 focused tests passed (purchased, cash-day detail, sales-by-day loan/phone). Files: `history_table.dart`, `sales_by_day_screen.dart`, `purchased_screen.dart`, `register_history_screen.dart`, `cash_history_screen.dart`, `warehouse_history_screen.dart`, `finance_person_screen.dart`, `credit_screen.dart`, `audit_log_screen.dart`. Open: demo seed refreshed after later schema changes.

## Item 6 — CL-1..CL-6 collect-later pickup and warehouse flow

DONE for local engine, UI, web API/SQL; final SQL replay and psql suites passed (see Final verification). Summary:
- Local schema v47: `picklist_items.pickup_milliunits` and `pickup_store_id`. Server migration `20270117000000_review_fixes.sql` has both columns, updated `pos_sync_apply_inventory_base`, updated waiting/record pickup RPCs with at-warehouse free quantity, `pos_send_pickup_to_warehouse`, and `pos_toggle_picklist_pickup_item`.
- Local engine: collect-later auto list carries take-now only; exact tick writes PICKUP; warehouse store differs from sale store posts TRANSFER; send-to-warehouse copies waiting quantity; cancel/record subtract at-warehouse quantity.
- UI: Pickups detail has per-line Hand over and Send to warehouse, warehouse store picker, and At warehouse count.
- Verification: `dart analyze` clean in pos_core, pos_contracts, pos_local_engine, pos_cloud_engine; `flutter analyze --fatal-infos` clean; new `collect_later_warehouse_test.dart` 4 passed; pickup screen tests passed; existing pickup/collect-later/credit tests passed; `deno fmt`/`deno check index.ts`/picklist+architecture tests passed. Added SQL proofs in `backend/supabase/tests/collect_later/review_fixes_test.sql` and CI steps.

## Item 7 — CN-1..CN-4 customer number

DONE for entity, local/cloud repositories, sync pull, server trigger/backfill, web customer API, and UI display/search. Summary:
- `pos_customers.customer_no` per-tenant server sequence trigger; existing rows numbered by created_at, id; unique index; offline customers show "New".
- Customers table, credit screen, and POS credit picker show number; Customers screen search matches number, name, phone; phone duplicate shows a warning naming the existing customer number/name on local UI and in web response.
- Verification: `flutter analyze --fatal-infos` clean; credit repository, repayment, void credit guard, collect-later warehouse tests 30 passed; screen matrix 228 passed; `deno check index.ts` and picklist/architecture tests passed. Added SQL proofs in `backend/supabase/tests/credit/customer_numbers_test.sql` and `customer_numbers_concurrency.sh` (two devices), plus CI steps.

## Final verification (2026-12-16)

- Cold replay on empty PostgreSQL 17 (scratch container): `replay_migrations.sh` passed, 53 migrations applied.
- PostgreSQL suites: all 32 passed in CI order (existing 29 plus `review_fixes_test.sql`, `customer_numbers_test.sql`, `customer_numbers_concurrency.sh`).
- `flutter analyze --fatal-infos`: 0 issues.
- Full `flutter test`: 1467 passed, 1 skipped, exit 0.
- Dart: `dart analyze` clean in pos_core, pos_contracts, pos_local_engine, pos_cloud_engine; `dart test` in pos_core 71 passed.
- Deno: `deno fmt --check` clean; `deno check` clean for licensing, pos-api, sync; tests 158 passed.
- Demo seed test with `UPDATE_DEMO_SEED=1`: passed.
- `flutter build web --release -t lib/main_web.dart`: passed.
- `graphify update .`: passed.

Fixes found during full verification:
- Server migration `20270117000000_review_fixes.sql`: customer-number trigger no longer overwrites `updated_at` (newest-wins sync still applies deletes/edits); warehouse tick permission accepts `pickups` or `warehouse`/`warehouse_fill`; tick posts stock transfer through `pos_apply_stock_operation` (ledger-guarded balances); tick PICKUP uses the sale line's `sale_id`; replayed tick on a completed list is idempotent.
- Inventory POS search no longer selects `bought_price_minor_units`/`avg_cost_mm` (cost stays hidden).
- Restored the camera proof badge in the cash day table, the value-taken column in warehouse day history, and kept the exact customer name in the POS customer picker (number moved to subtitle).
- Regenerated v47 schema snapshots (`fresh_v47.json`, `*_post.json`, `fresh_vs_upgraded_*.json`).
- Docs updated: `docs/CLOUD_SYNC.md`, `docs/api/pos-api.md`, `docs/DATABASE.md`, `backend/supabase/migrations/README.md`.
