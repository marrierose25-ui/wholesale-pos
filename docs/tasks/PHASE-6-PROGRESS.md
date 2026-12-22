# Phase 6 — Printing (F3) Progress

## Checkpoint 1 (partial)

DONE
- Item 1 — Shop profile backend/frontend mostly done: pos_core ShopProfile entity; pos_contracts ShopProfileRepository + AppBackend.shopProfile; local schema v49 `shop_profile` table (`_onCreate` + `oldVersion < 49`), SqfliteShopProfileRepository (owner-only save, outbox `shop_profile`), sync outbox/pull handler + tableOrder + export/import; cloud repository; server migration `20270119000000_shop_profile.sql` (table, RLS, pos_get/pos_save_shop_profile, pos_sync_apply_inventory_base copy with priority 2 and OWNER-only branch); pos-api get_shop_profile/save_shop_profile + OWNER_ONLY + sync/index.ts pull/alias/mutable; NativeBackend/CloudBackend getters; Settings "Shop details" section (owner only) with logo picker (resize 512 px PNG, <=200 KB) and controllers.
- Item 2 — Print engine files created: `frontend/lib/core/printing/` print_fonts.dart (Noto Sans + Noto Sans Ethiopic loaded once from `assets/print_fonts/`), print_document.dart (A4, 15 mm, header/meta/sections/footer, repeating table header), print_table.dart, print_actions.dart (Print via layoutPdf, Save PDF via conditional save_pdf_io/web), print_format.dart. Fonts + OFL.txt downloaded; pubspec lists `assets/print_fonts/`.
- Item 3 (partial) — Template files written: bulk_order_print.dart, sale_receipt_print.dart, pickup_slip_print.dart, purchase_print.dart, shift_close_print.dart, credit_statement_print.dart. Not yet wired to screens.

NOT DONE
- Item 3: monthly report template (Item 4), history/report screen print buttons, report-tab print models, monthly report entry, tests and SQL suites, docs, full verification.
- Tests for Item 1/2 not written yet; no test/build runs yet in this phase.

## Checkpoint 2 (step 1 tests)

DONE
- Item 1 tests: `shop_profile_migration_test.dart` (v48->v49 + fresh), `shop_profile_pull_test.dart`, `shop_profile_repository_test.dart` (owner save + outbox; non-owner refused), `shop_profile_backup_test.dart` (export/import round trip) — 7 tests passed together.
- `router_test.ts`: `get_shop_profile` / `save_shop_profile` added to expected actions, owner-only test for save + any-signed-in read test; `authorization.ts` allows an empty feature list (`get_shop_profile: []`) and keeps `save_shop_profile` in OWNER_ONLY.
- SQL suite `backend/supabase/tests/shop_profile/shop_profile_test.sql` written and ci.yml step added after Bulk orders. Not executed yet (needs local PostgreSQL).

- `router_test.ts` run: 45 passed, 0 failed.
- `print_templates_test.dart` (6 tests) added and passed: each template builds with Amharic names, 120-row docs give >1 page; bulk order model asserts final prices only (no list price/discount/cost); shift close builds with Amharic cashier name.

NOT DONE (next)
- Item 3 wiring (PrintActions on bulk order detail, sale details, Pickups, Purchased detail, register history, credit detail; print_table.dart on the 9 HistoryTable screens; Reports tabs with canSeeCosts profit columns).
- Item 4 monthly report template + entry + section-6 contract method if needed.
- Remaining tests: monthly_report_test.dart, PrintActions widget tests, report-tab no-profit-columns test, screen_matrix_extra_test.dart re-check.
- Item 5 docs (DATABASE v49 + v45-v49 summary, CLOUD_SYNC shop_profile, feature-ownership, api docs + action inventory, migrations README incl. 20270118 function-name fix, user note).
- Full verification (a)-(i), windows/apk builds, SQL suite execution on PostgreSQL.

## Checkpoint 4 (wiring partial)

DONE
- Print header loader (`printHeaderLoader`/`loadPrintHeader`) registered by NativeBackend and CloudBackend (backed by `shopProfile.get()`).
- `HistoryTable` now embeds a `PrintActions` button that prints its own columns/rows via `print_table.dart` (covers all 9 HistoryTable screens automatically); added optional `printTitle`.
- `PrintActions` added to: bulk order editor/detail (BulkOrderPrintModel), sale details (SaleReceiptModel), Pickups detail (PickupSlipModel).
- `flutter analyze --fatal-infos`: clean after removing one unused test import (warning shown before that fix).

NOT DONE
- Pickups "Print slip" offer right after recording a pickup; Purchased detail button; register history entry button; credit customer detail button; Reports tab print models (profit columns only when canSeeCosts).
- Item 4 monthly report (template, entry, section-6 inventory method).
- Tests: monthly_report_test.dart, PrintActions widget tests (bulk order detail, sale details, Pickups, one HistoryTable), report-tab no-profit-columns test; re-run screen_matrix_extra_test.dart.
- Item 5 docs (DATABASE v49 + v45-v49 summary, CLOUD_SYNC, feature-ownership, pos-api docs + action inventory, migrations README incl. 20270118 row fix, user note, verification-history).
- Full verification (a)-(i), Windows/APK builds, SQL suite execution.

## Static analysis (partial checkpoint)
- `dart analyze` clean: pos_core, pos_contracts, pos_local_engine, pos_cloud_engine.
- `flutter analyze --fatal-infos`: clean after removing one unused import in `shop_details_section.dart` (last run before that fix showed 1 warning; not re-run yet).

## Checkpoint 5 (finish items 2-4 + tests)

DONE
- Step 1: all 9 HistoryTable screens carry explicit printTitle (audit log, credit, sales by day, finance person, item detail, purchased, cash history, register history, warehouse history).
- Step 2 wiring: Pickups offers "Print slip" right after a pickup is recorded; Purchased detail app-bar print (purchase template); register history shift entry print (shift_close template on RegisterDayScreen); credit customer detail print (credit_statement template); every Reports tab prints through print_table.dart (KPIs 2-column block + tab tables; cost/profit columns only when canSeeCosts); sale receipt loads loan customer's credit balance via creditRepository.customerOutstandingMinorUnits (threaded through SalesByDayScreen/DaySalesScreen/RegisterScreen/RegisterHistoryScreen/RegisterDayScreen/DashboardScreen/main/app_shell).
- HistoryTable header overflow fixed (print button width added to total width).
- Item 4: monthly_report_print.dart (10 sections, empty tables print No data), monthly_report_loader.dart (built only from contracts), Reports app-bar "Monthly report" button (owner/canSeeCosts) with month picker defaulting to last month, Print + Save PDF.
- Tests: monthly_report_test.dart (2 tests), print_widgets_test.dart (5 tests: PrintActions on bulk order detail, sale details, Pickups, HistoryTable; report-tab model no profit columns without canSeeCosts + monthly button gating), print_templates_test.dart monthly report 120-row test. screen_matrix_extra_test + reports_redesign_test green (238 tests).

NOT DONE
- Item 5 docs + full verification (a)-(i), builds, SQL suites, final report.

## Checkpoint 6 (final)

DONE
- Fixed pre-existing issues found by verification: HistoryTable header overflow; save_pdf_io.dart no longer imports dart:io (uses file_selector XFile.saveTo + defaultTargetPlatform) so web graph is clean; ShopDetailsSection loads on Edit tap so settings tests have no pending sqflite timer; schema characterization table count 43 (+shop_profile); schema snapshots regenerated for v49.
- Item 5 docs: DATABASE (v49 + v45–v49 summary), CLOUD_SYNC (shop_profile), feature-ownership (printing + shop_profile owner-only), pos-api.md + api-action-inventory.md (get/save_shop_profile, totals 139), migrations README (20270113–20270119 UNAPPLIED staging first, 20270118 real function names), owner-guide printing/monthly report note, verification-history Round 2 final.
- Verification: (a) analyze clean; (b) flutter test 1529 passed, 1 skipped, 0 failed; (c) pos_core 84 passed, other packages analyze clean/no tests; (d) deno check 3 clean, pos-api 124 passed; (e) SQL suites 34 passed, 0 failed (local PostgreSQL 18.6, PG17 Docker unavailable); (f) web release build exit 0; (g) database tests 120 passed both runs; (h) demo seed regenerated and passed; (i) graphify updated (9167 nodes). Windows build failed MSB8066 flutter_assemble; APK result in final report.
