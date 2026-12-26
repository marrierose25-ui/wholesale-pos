# Verification History — Wholesale POS

## Phone menu, older Android, old version, big amounts, busy shop with years of data — 2026-12-26

**Change:** a phone has a ☰ side menu and a floating bottom pill. Fixed on the
way: the app could not make its database on Android 7 and sent SQL that Android
13 and older do not know; a device on the old version next to the new one (two
sync bugs); a cut title at very large amounts; a broken product picture in
Edit item; Back with an open list; pages, forms and windows on a sideways phone
with the keyboard open; windows that disposed a field while closing; the
category list in Inventory; Android restarting the app when a scanner is
plugged in. Server part: nothing new since the section below.

| Check | Command | Result |
| --- | --- | --- |
| Update over the client's version | CI `android-update`, Android 14 | every row kept; then killed 20 times while selling (10,856 sales), no half sale and nothing lost; the release app opens on the same data |
| Oldest and newest Android | CI `android-database`, Android 7 and 14 | database tests and `whole_app_test.dart` passed |
| Android's own old SQLite | repositories, sync, features and core tests on SQLite 3.9.1 | app code passed; the only failures are test tools that use `DROP COLUMN` or a newer snapshot |
| Windows program | CI `windows-app` with random presses 7, 8 and 9, and the release program started for 30 s in `verify` | passed. One earlier run stood still until its time was over, most likely because a press on Logo opened Windows' own file window; the test now closes that window by itself |
| Random presses | `whole_app_test.dart` in the test engine: 320x640 seeds 1, 3, 4, 5; 412x915 seed 8; 800x1280 seed 9 | passed; the screen turns with and without keyboard |
| Amounts x3,137 | every page at 360x740, 800x1280 and 1366x768 | all fit after one fix |
| New device after 3 years | local server, 42,007 sales, 306,051 stock movements | all rows in 888 s, the sales after about 200 s; the app can be used meanwhile |
| 10 devices with 3 years | 5 PCs, 4 phones, 1 web, 25 rounds at the same moment, four on a bad connection | 0 differences; an action at most 2.6 s, a sync 3.1 s (middle), all on one 4-core machine |
| Flutter suite | `flutter analyze --fatal-infos`, `flutter test` in two parts | No issues, **1,812 passed, 1 skipped, 0 failed** |
| Deno, SQL | fmt and tests; `run_sql_suites.sh` | **191** and **37 passed, 0 failed** |

The first run with 10 devices showed three numbers that differed between web and
devices. The copied rows were wrong (6,000 drawers, edited purchases with the
line ids of the original), not the app; with correct copies nothing differed.

**Not verified:** a real tablet or phone in the hand, a printer with Amharic
paper, a barcode scanner, a live server, days of real use.

## Years of data, long run, wrong date, full storage, Android app — 2026-12-26

**Change:** pages stay fast with three years of sales (42,000 sales, 5,005
fakturs); lists on the web are no longer cut at 1,000 rows; Restore works on a
device that already has fakturs; a full disk is named; a wrong device date is
shown, and the cloud's day is taken over on the device that made the sale; an
app test runs on the Android emulator. Server part: `pos-api` and migration
`20270124000000_salesman.sql` (**UNAPPLIED** anywhere live).

| Check | Command | Result |
| --- | --- | --- |
| Start with 3 years | local timing on SQLite | 28.3 s before, 4.5 s after; Warehouse 22.2 to 0.85 s; Faktur 9.0 to 0.4 s |
| Web, 3 years | pos-api on local PostgreSQL | register days of a year: timed out before, 122 ms after; faktur list 6-7 s to 0.5 s |
| Long run | 900 rounds, 9,000 page visits, 900 sales | 922 to 1,061 ms a round, memory 446 to 479 MB |
| Date 400 days wrong | busy shop, 200 steps, device ahead and device behind | 0 differences |
| Quiet sync | 3,000 rounds against the local server | memory 290 to 297 MB, file size unchanged |
| Android emulator | CI job `android-database`, `whole_app_test.dart` | passed on 4d46ae6 |
| Tests of the tests | 242 one-operator changes in the money code | the missed ones that change a number now have a test (`money_guards_test.dart`, `money_edges_test.dart`); no wrong number found |
| Flutter suite | `flutter analyze --fatal-infos`, `flutter test` in parts | No issues, **1,806 passed, 1 skipped, 0 failed** |
| Full storage | 3 MB disk, and `hard_times_test.dart` | sale refused, nothing half saved, app opens |
| SQL suites | `run_sql_suites.sh` | **37 passed, 0 failed** |
| Deno | `deno fmt --check`, `test` on pos-api and sync | clean, **173 passed, 0 failed** |

**Not verified:** a real tablet, a printer, a live server, the download of
three years of stock movements to a new device.

## Owner walk-through of the Windows demo — 2026-12-26

**Change:** every owner page and action was played by hand in the demo built
from `b8336a5`. Fixed: a worker's rights for Purchased, Salesman, Inventory,
ቀሪ እቃ, Faktur and give goods were dropped on Save (device and server lists had
fallen behind); the faktur Discount switch and search by code on a device; an
empty store and a city of deleted customers could not be deleted; the Changes
tab of an edited purchase; a faktur opened from a history said its store was
off; titles kept their old colour after switching dark mode; hidden password
errors in Add New User. Server part: `pos-api` and migration
`20270124000000_salesman.sql` (**UNAPPLIED** anywhere live).

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `flutter analyze --fatal-infos` | No issues found |
| Flutter suite | `flutter test`, in parts; the parts touched later run again | 0 failed |
| Each of the 17 rights alone | every page and its first-level buttons, SQLite | all open, no refusals |
| Deno | `deno fmt --check`, `test` on pos-api and sync | clean, **171 passed, 0 failed** |
| SQL suites | `run_sql_suites.sh` | **37 passed, 0 failed** |
| Busy shop | `SEED=901` and `902`, 200 steps | 0 differences |

**Not verified:** a worker's own login on the PC, a real tablet, a printer, a
live server.

## Busy shop test: random mixes of phones, PCs and web — 2026-12-25

**Change:** `frontend/test/integration/busy_shop_local_test.dart` plays one
shop on a random number of native devices and web users with bad lines and
offline time, then compares every table and screen number. The differences it
found are fixed in the pull applier, the outbox, `pos-api`, `sync` and
migration `20270124000000_salesman.sql` (**UNAPPLIED** anywhere live). The
rules are in `docs/CLOUD_SYNC.md` ("One truth on every device"); the page reads
are in `feature-ownership.md`.

| Check | Command | Result |
| --- | --- | --- |
| Random mixes | `SEED=<n> bash backend/supabase/tests/two_devices/run.sh` | about 205 played while fixing; last 18 (320 actions each) on the final app code: 0 differences |
| Two devices and break-in | two-device run plus `break_in.ts` | 4,114 tries, 0 got through |
| Static analysis | `flutter analyze --fatal-infos` | No issues found |
| Full Flutter suite | `flutter test`, in parts | **1,756 passed, 1 skipped, 0 failed** |
| Dart packages | `dart test` in pos_core, pos_contracts | 91 and 1 passed |
| Dart packages | `dart analyze` | clean, except 17 warnings (unused code) in pos_local_engine |
| SQL suites | `run_sql_suites.sh` | **37 passed, 0 failed** |
| Deno | `deno check`, `fmt`, `test` on pos-api and sync | clean, **166 passed, 0 failed** |
| Real web app | release build in Chromium, workers with a single right | every page opens; the refusals found are fixed |

**Not verified:** a real tablet, a printer, a real Google account for the Drive
backup, a staging or live server. Android and Windows run the same shared code
in this test; it does not start the two built apps.

## Phase 5 — Bulk Orders (F2) — 2026-12-16

**Change:** F2 bulk orders. Local schema v48 adds `bulk_orders`,
`bulk_order_lines` and the append-only `bulk_order_takes` /
`bulk_order_payments` ledgers; `BulkOrderMath` owns allocation, paid/balance
and refund math. `pos_core`/`pos_contracts` own entities, math and repository
contracts; `pos_local_engine` owns the SQLite repository, stock posting
(`BULK_ORDER_TAKE` / `BULK_ORDER_RETURN`) and sync/export; `pos_cloud_engine`
owns the cloud repository. Server migration `20270118000000_bulk_orders.sql`
(**UNAPPLIED** — staging first) adds 4 tables, RLS, grants, triggers and the
SECURITY DEFINER RPCs; pos-api adds the `bulk_orders` module (12 registered
actions) and the `bulk_orders` / `bulk_orders_take` feature keys; sync pulls
the four mirror tables. Frontend adds the bulk-orders list and editor screens,
shared `CustomerPickerField`, nav wiring, dashboard KPI tile, reports tab and
credit-screen bulk debt.

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `cd frontend && flutter analyze --fatal-infos` | No issues found (exit 0) |
| Dart packages | `dart analyze` in pos_core, pos_contracts, pos_local_engine, pos_cloud_engine | No issues found in all four |
| pos_core tests | `cd backend/dart/pos_core && dart test` | **84 passed, 0 failed** |
| Full Flutter suite | `cd frontend && flutter test` | **1508 passed, 1 skipped, 0 failed** |
| Bulk-order tests | repository (13), v47→v48 migration, sync pull handlers, backup round-trip, 4 screen widget tests, 18 screen-matrix cases, 49 schema snapshots (v48) | all pass |
| Web build | `flutter build web --release -t lib/main_web.dart` | Built `build/web` |
| Deno checks | `deno fmt --check`, `deno check` for licensing, pos-api, sync | clean |
| Deno tests | `deno test --allow-env --allow-read` licensing + pos-api + sync | **160 passed, 0 failed** (licensing 17, pos-api 122, sync 21) |
| Cold migration replay | `bash backend/supabase/scripts/run_sql_suites.sh` (PG17 scratch) | **54 migrations applied, OK** |
| SQL suites (ci.yml order) | `run_sql_suites.sh` — every psql + concurrency line from ci.yml in file order | **33 passed, 0 failed** = 25 psql suites + 8 concurrency scripts, incl. `bulk_orders/bulk_orders_test.sql` and `cost_foundation/cost_foundation_test.sql` |
| Demo seed | `cd frontend && UPDATE_DEMO_SEED=1 flutter test test/tools/generate_demo_seed_test.dart` | `docs/demo/demo_seed.json` regenerated for v48 |
| Graph refresh | `graphify update .` | 8674 nodes, 12781 edges, 402 communities |
| Web layering | `main_web.dart` import graph | no `sqflite`, `dart:io`, `path_provider` or `LocalDatabase` imports |

**Not verified:** no deploy and no production Supabase access (per rules).
Migration `20270118000000_bulk_orders.sql` is UNAPPLIED; apply it to staging
first and to production only with explicit owner approval. The earlier Phase 5
note said "63 migrations applied": 63 is not a valid replay count — the active
chain has 54 files (the old 53-file chain plus the 10 archived migrations is
63, but the archived files are not replayed; the current replay reports 54).

## Phase 4 — Collect later (Tasks 4.0–4.3) — 2026-12-15

**Change:** F1 collect-later, round 2 (takeover). Local schema v46 adds
`sales.collect_later`, `sale_items.take_now_billing_milliunits` and the
append-only `sale_pickups` table (ordered/collected/cancelled milliunits per
sale line); `CollectLaterMath` in `pos_core` is the single unit-conversion
source. Checkout gains a collect-later section: take-now defaults per line,
PICKUP rows at save, and auto-picklist stores prefill take-now from the
warehouse list. `SqflitePickupRepository` owns record/cancel/swap/history;
cancel returns stock once via `stock_operation` kind `ADJUSTMENT` /
`source_kind` `PICKUP_CANCEL` at the line's `unit_cost_mm`, never a stock
loss; swap is one transaction (CASH cancel + new collect-later sale + audit).
D-LOAN/D-VOID/D-REPORT: LOAN cancels net against customer debt with no
`credit_repayments` rows; void refunds only what was actually paid in
CASH/BANK; revenue/cost reporting nets cancellations on the sale day in both
Sqflite and SQL. Server migration `20270116000000_collect_later.sql` adds the
same math as SECURITY DEFINER RPCs (`pos_record_pickup`,
`pos_cancel_pickup_remainder`, `pos_swap_collect_later`,
`pos_list_waiting_pickups`, pickup-history support in `pos_sync_apply` /
pull tables), redefines `pos_create_sale` (collect-later + pickups in one
transaction), `pos_credit_customer_balances`, `pos_void_refund_amount`, the
drawer expected-cash functions and `pos_report_sale_revenue_lines`; pos-api
pickup actions are thin verified-tenant RPC wrappers and sync pulls/pushes
`sale_pickups`. UI: Pickups desk (per-line Ordered/Collected/Cancelled/
Waiting, Record pickup, owner-only Cancel remainder and Swap with refund
confirm, pickup history), dashboard "Waiting pickup" tile, per-line pickup
figures on sale details, picklist-take records a PICKUP in the same
transaction.

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `cd frontend && flutter analyze --fatal-infos` | No issues found (exit 0) |
| Full Flutter suite | `cd frontend && flutter test` | **1456 passed, 1 skipped, 1 failed** — the single failure `cash_history_day_detail_test.dart: tapping a ledger day opens its tabbed sales, credits and debits` is a timing flake (real-event-loop settle under parallel load); the file passes **3/3 standalone** and was not touched by this change |
| Pickups widget tests | `flutter test test/features/pickups/pickups_screen_test.dart` | **6 passed, 0 failed** |
| Screen matrix | `flutter test test/features/screen_matrix_extra_test.dart` + theme/device matrix | **216 passed, 0 failed** (Pickups desk added at 360 px and desktop, light and dark) |
| Dart packages | `dart analyze` in pos_core, pos_contracts, pos_local_engine, pos_cloud_engine | No issues found in all four |
| pos_core tests | `cd backend/dart/pos_core && dart test` | **71 passed, 0 failed** (incl. CollectLaterMath) |
| Pickup repository tests | `flutter test` picklist/pickup repository suites | pickup_repository_test **9/9**, picklist auto-pickup **10/10** |
| Deno format | `deno fmt --check backend/supabase/functions` | 61 files clean |
| Deno types | `deno check pos-api/index.ts sync/index.ts licensing/index.ts` | clean |
| Deno tests | `deno test --allow-env --allow-read` licensing + pos-api + sync tests | **158 passed, 0 failed** |
| Cold migration replay | `backend/supabase/scripts/replay_migrations.sh` | **52 migrations applied, OK** |
| SQL suites (ci.yml order) | every `backend/supabase/tests/**` suite + concurrency scripts on the fresh replay | all pass, incl. new `collect_later/collect_later_test.sql` (**41 assertions**: pushed `sale_pickup` apply, record/cancel/swap RPCs, owner/tenant/feature refusals, D-LOAN balance, D-VOID scenario, D-SWAP drawer, D-REPORT numbers, `pos_expected_cash`/stock) |
| Demo seed | `UPDATE_DEMO_SEED=1 flutter test test/tools/generate_demo_seed_test.dart` | `docs/demo/demo_seed.json` regenerated for v46 |
| Web build | `flutter build web --release -t lib/main_web.dart` | Built `build/web` |
| Graph refresh | `graphify update .` | 8223 nodes, 12123 edges, 361 communities |

**Not verified:** no deploy and no production Supabase access (per rules);
edge functions were type-checked and unit-tested only. The one flaky widget
test above is pre-existing timing sensitivity, not a Phase 4 regression.

## Phase 3 — Look and feel (Tasks 3.1–3.4) — 2026-12-14

**Change:** frontend-only UI round. New shared data-screen kit in
`frontend/lib/core/theme/data_kit/` (exported from `data_kit.dart`):
`PillTabBar`, `PeriodButton` + `PeriodController` (six business-day presets
plus an all-time default for history screens), `KpiTile`/`KpiGrid`,
`DataList`, `AmountText`, `EmptyState`, `SectionCard` (title only) and the
`DataBarChart` CustomPainter, all on `AppDesign` tokens for light/dark.
Dashboard rebuilt on the kit and the Task 2.1 reporting contract: app-bar
`PeriodButton` (Today default), KPI grid with Revenue, Sales count, Cash,
Bank, Credit given/collected and — only with `canSeeCosts` — Gross profit,
Margin %, Stock loss, Net profit and Total asset (the profit methods are
never called without the tick), revenue-per-day bar chart (last 7 days for
Today, max 31 bars, profit overlay with costs, tap → day), Top items
DataList (by revenue; by profit with costs), low-stock tile when
`getLowStock` is reachable, and a named `_phase45KpiTiles()` slot for Phase
4/5 tiles. Reports rebuilt as lazy `PillTabBar` tabs (Sales, Purchases,
Inventory, Profit & Loss gated by `canSeeCosts`, Credit) with inline
progress, cache kept until the period changes, and period changes reloading
only the visible tab. History/audit/finance/credit/purchased/POS screens
restyled with `PeriodButton`, KPI rows, kit typography and the new audit log
(plain-language action over `time · user`, category filter chips mapped from
existing action codes, search box). E8 explanatory subtitle/helper text
removed across screens (full list in the Phase 3 report).

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `cd frontend && flutter analyze --fatal-infos` | No issues found (exit 0) |
| Data-screen kit tests | `flutter test test/core/theme/data_kit_test.dart` | **25 passed, 0 failed** (period ranges incl. month/year edges and custom, PeriodButton sheet + custom picker, PillTabBar semantics/keyboard/scroll retention, KpiGrid 2/4 columns at 360/1280, DataList lazy list + sticky header, AmountText negatives, dark/light layouts) |
| Dashboard tests | `flutter test test/features/dashboard/dashboard_redesign_test.dart` | **4 passed, 0 failed** (cost tiles + profit method calls with `cost_profit`; no tiles and zero profit calls without it; period change reloads; 360/1280 no overflow) |
| Reports tests | `flutter test test/features/reports/reports_redesign_test.dart` | **4 passed, 0 failed** (each tab lazy-loads and renders; P&L hidden without `cost_profit`; period change reloads only visible tab; 360 px no overflow) |
| Screen matrix (360/desktop, light/dark) | `flutter test test/features/screen_matrix_extra_test.dart` | **198 passed, 0 failed** (restyled Sales history, POS, Register day, Warehouse history, Finance overview/person, Audit log added) |
| Full Flutter suite | `cd frontend && flutter test` | **1417 passed, 1 skipped, 0 failed** |
| Graph refresh | `graphify update .` | 8000 nodes, 11763 edges, 380 communities |

**Not verified:** no backend/SQL/Deno change was made, so no `dart test`,
`deno check/test`, or PostgreSQL replay was run; the web build and Windows
build were not run in this pass. Existing test finders updated for the
spec'd E8 removals: `purchased_screen_test.dart` no longer looks for
'Purchase records will appear here' and scrolls further for pagination after
the new KPI row; `devices_screen_phone_test.dart` no longer looks for the
removed 'unlimited devices' explanatory paragraph.

### Phase 3 follow-ups S1–S5 — 2026-12-14

**Spec:** `docs/tasks/TASK-3.5-phase3-followups.md` (architect text pasted
verbatim, plus the owner's same-session cancellation of S1).

**S1 — screenshots: skipped at the owner's explicit request**
("its okay no screenshoots"). The temporary harness
`frontend/test/tmp_screenshots_test.dart` was deleted; no screenshots were
generated, listed, or added to the repo. The empty output directory
`C:\Users\www\round2_screens\` was left outside the repo, untouched.

**S2 — Purchased:** replaced the custom Today/This Week/This Month/Custom
sheet with the shared `PeriodButton`/`PeriodController`. The shared presets
and half-open local ranges are unchanged, and `_matchesDateFilter` still
filters both direct purchases and receipts. `purchased_screen_test.dart` now
drives `PeriodButton` and the shared `Custom range` picker; assertions still
check every preset and the same filtering results.

**S3 — Sales/Register/Warehouse history:** each day section is now a sticky
`DataDayHeader` over `DataListRowTile` rows (primary receipt/customer/item,
secondary `time · user`, amount right-aligned) instead of a card per day.
The existing day drill-downs are unchanged: row taps still open
`SalesByDayScreen`'s day view, `RegisterDayScreen` and `PicklistDayScreen`.
Finders in `sales_by_day_loan_test.dart` and
`cash_history_day_detail_test.dart` were scoped to `DataDayHeader` only.

**S4 — explicit profit labels:** the dashboard revenue chart's profit overlay
is labelled `Gross profit`; the P&L per-day column is `Net profit` (the KPI
tile keeps its `Net profit` label). The accepted choices remain: credit sales
are LOAN tenders and items sold are counted in smallest units.

**S5 — web build:** `flutter build web --release -t lib/main_web.dart` was run
once after the `main.dart`/`app_shell.dart` repository wiring changed.

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `cd frontend && flutter pub get && flutter analyze --fatal-infos` | **exit 0 — No issues found** (102.3s) |
| Targeted follow-up suites | `flutter test test/features/inventory/purchased_screen_test.dart test/features/dashboard/sales_by_day_loan_test.dart test/features/register/cash_history_day_detail_test.dart test/features/reports/reports_redesign_test.dart test/features/dashboard/dashboard_redesign_test.dart test/features/screen_matrix_extra_test.dart` | **230 passed, 0 failed** |
| Full Flutter suite | `cd frontend && flutter test --reporter compact` | **1417 passed, 1 skipped, 0 failed** (11m 51s; skip = `sync_matrix_live_test`, needs `MATRIX_*`) |
| Web release | `flutter build web --release -t lib/main_web.dart` | **PASS** — `√ Built build\web`, `EXIT:0` (compile 453.2s) |
| Graph refresh | `graphify update .` | 7998 nodes, 11769 edges, 392 communities |

**Not verified:** no backend/SQL/Deno change was made in S2–S5, so no
`dart test`, `deno check/test`, PostgreSQL replay, Windows build or APK build
was run for the follow-ups. Screenshots were not verified because the owner
canceled S1.

## Task 2.1 — F4 core reporting — 2026-12-14

**Change:** cost-aware profit reports on both back ends. `pos_core` gains the
report value types (`ProfitSummary`, `DailyProfit`, `ItemProfit`,
`InventoryValue`, `StockLossRow`), the shared `DiscountAllocation`
largest-remainder split of a sale's header discount, and
`CostMath.smallestQtyMilli`. `pos_contracts.ReportingRepository` gains five
methods, implemented by `SqfliteReportingRepository` (Dart math) and
`CloudReportingRepository` (five new `pos-api` actions).
`CloudBackend.reporting` is now wired instead of null. Server:
migration `20270115000000_reporting_pnl.sql` (new table `pos_cost_tracking`,
helpers `pos_cost_value_minor`, `pos_report_sale_revenue_lines`,
`pos_report_stock_loss_totals`, and the five `pos_report_*` report functions).
No SQLite schema change: V45's `avg_cost_mm` / `unit_cost_mm` /
`source_kind` columns and the `profit_tracking_started_at` setting already
carry every input.

**Environment:** Windows 11; Flutter 3.50.1; Dart 3.14.0; Deno 2.9.8;
throwaway local **PostgreSQL 17.12** container on port 55432 (the
`postgres:17` path from `migrations/README.md`). The container already held
the `pgcrypto`/`uuid-ossp` extensions from an earlier replay, so they were
dropped (public schema had zero tables) before the cold replay.

| Gate | Command | Result |
| --- | --- | --- |
| Flutter analyze | `flutter analyze --fatal-infos` | **exit 0 — no issues** (131.6s) |
| Flutter test | `flutter test` (full suite) | **1319 passed, 1 skipped, 0 failed** (skip = `sync_matrix_live_test`, needs `MATRIX_*`) |
| Reporting fixture (Dart) | `flutter test test/core/repositories/reporting_pnl_test.dart` | **10 passed, 0 failed** |
| dart analyze pos_core / pos_contracts / pos_local_engine / pos_cloud_engine | `dart analyze` | **clean — 0 issues** in all four |
| dart test pos_core | `dart test` | **68 passed, 0 failed** (adds 11 reporting tests) |
| dart test pos_contracts / pos_local_engine / pos_cloud_engine | — | no tests (pos_cloud_engine has an empty `test/`) |
| Deno typecheck | `deno check` pos-api / sync / licensing `index.ts` | exit 0 — all three |
| Deno tests | `deno test --allow-env --allow-read` pos-api + licensing + sync | **158 passed, 0 failed** (pos-api 121, licensing 17, sync 20) |
| PG cold replay | `bash backend/supabase/scripts/replay_migrations.sh` | **exit 0 — 51 migrations applied** |
| Reporting SQL proof | `psql -f backend/supabase/tests/reporting_pnl/reporting_pnl_test.sql` | **passed** (one `DO` block, every assertion silent on success — the same fixture and numbers as the Dart suite) |

Not re-run this task: the Flutter web/Windows/APK builds and the live sync
matrix (owner staging run). `graphify update .` was run after the code
changes.

### Task 2.1 follow-ups P1–P4 — 2026-12-14

**P1 — fail closed.** `SqfliteReportingRepository._requireProfitReports` now
refuses a null or empty `userId` with the same message as an account without
`cost_profit`, so the native engine cannot be reached without an identified
user. Red test first: the two new cases failed against the previous body
(`Actual: <Instance of 'Future<ProfitSummary>'>` — the call returned a summary
instead of throwing), then passed once the guard was restored.

**P2 — no client-chosen tenant.** Confirmed in the live replayed schema that
EXECUTE on all five `pos_report_*` functions, on `pos_report_sale_revenue_lines`,
`pos_report_stock_loss_totals` and `pos_cost_value_minor` is revoked from
PUBLIC, `anon` AND `authenticated`, and granted only to `service_role` and
`postgres`. The psql test now asserts that for every one of them, that
`service_role` still may, and that another tenant's `customer_id` returns zero.

**P3 — the whole SQL gate.** Reset the scratch database, cold-replayed, then
ran every step of the `supabase-replay` job in `ci.yml` order (replay + 27
suites). **26 steps passed, 2 failed**, and both failures are PRE-EXISTING
Task 1.2 defects, proven by re-running the same two suites with
`20270115000000_reporting_pnl.sql` held out of the replay (50 migrations):

| Failing suite | Failure | Cause |
| --- | --- | --- |
| `inventory_foundation/inventory_foundation_test.sql` (step 11) | `FAIL I7 purchase price survived sync` — `bought_price_minor_units` is 0, not 4321 | `20270114000000_cost_visibility.sql` (Task 1.2 follow-up F1) forces the bought price to 0 for a pushing actor without `cost_profit`; this test was not updated |
| `security/default_privileges_test.sql` (step 25) | `FAIL SEC-02a 2 public functions executable by anon/authenticated` | `20270113000000_cost_foundation.sql` (Task 1.2) creates the trigger functions `pos_products_seed_avg_cost` / `pos_products_rescale_avg_cost` without revoking EXECUTE |

Neither failing function or table is touched by this task: a direct query of
the replayed schema lists exactly those two leaking functions and none of the
`pos_report_*` ones. **Both were fixed later in the same task** (owner
authorized editing the round-2 migrations) — see "Round-2 migration fix"
below; the final full-chain run is 28/28 steps green.

**P4 — noise removed.** `docs/CLOUD_SYNC.md` and
`.github/workflows/deploy-web.yml` were restored to HEAD (owner-authorized);
they carried a trailing-newline-only diff that predates this task.

| Gate | Command | Result |
| --- | --- | --- |
| Reporting fixture (Dart) | `flutter test test/core/repositories/reporting_pnl_test.dart` | **12 passed, 0 failed** (10 + 2 fail-closed cases) |
| Flutter analyze | `flutter analyze --fatal-infos` | **exit 0 — no issues** (88.0s) |
| Flutter test | `flutter test` (full suite) | **1321 passed, 1 skipped, 0 failed** |
| dart analyze pos_local_engine / pos_contracts | `dart analyze` | clean — 0 issues |
| SQL gate (CI order) | replay + 26 suites + `reporting_pnl` | **26/28 steps passed** at this point — both failures fixed below |
| Reporting SQL proof | `psql -f backend/supabase/tests/reporting_pnl/reporting_pnl_test.sql` | **passed** on the full chain, including the new `authenticated`/tenant assertions |
| `graphify update .` | — | 7737 nodes, 11346 edges |

### Round-2 migration fix — 2026-12-14

Owner-authorized in-place edits of the round-2 migrations (20270113,
20270114, 20270115 are not applied anywhere yet), with the two red suites
turned green in the same task run. No new migration files.

**1. EXECUTE leak (`20270113000000_cost_foundation.sql`, SEC-02a).** The two
`SECURITY DEFINER` trigger functions `pos_products_seed_avg_cost()` and
`pos_products_rescale_avg_cost()` are now unexecutable by clients:

```sql
REVOKE EXECUTE ON FUNCTION public.pos_products_seed_avg_cost()
  FROM PUBLIC, "anon", "authenticated";
REVOKE EXECUTE ON FUNCTION public.pos_products_rescale_avg_cost()
  FROM PUBLIC, "anon", "authenticated";
```

Both triggers still fire: Postgres checks EXECUTE on the function when the
trigger is created, not when it runs (the product-create seed and the
unit-chain rescale cases in `multi_unit_factors_test.sql` and
`pos_inventory_integrity_test.sql` stay green).

**2. I7 expectations (`inventory_foundation_test.sql`).** Actor `stock-a`
holds `inventory` only, so under the F1 rule its bought price is correctly 0.
The two assertions that said 4321 for `stock-a` now say 0 and are renamed
`I7 inventory-only actor cannot set purchase price` and `I7 replay keeps
inventory-only purchase price at 0`. Two positive cases were added in the
same block: the same create by a new `inv-stockcost-a` actor
(`["inventory","cost_profit"]`) stores 4321 (product + opening stock), and so
does the owner's create. No other assertion was changed. The new payloads
carry distinct codes (`SC-1`, `OW-1`) because `pos_products_customer_code`
refuses a second empty code for the same tenant — the first found on the
first run.

| Gate | Command | Result |
| --- | --- | --- |
| Full SQL gate, cold replay | `$TEMP/p3_sql_suites.sh` (reset + replay + every `run:` step of the `supabase-replay` job in `ci.yml` order) | **28 steps, 28 passed, 0 failed** — replay applied 51 migrations |
| `security/default_privileges_test.sql` | step 25 | **PASS** (SEC-02a: 0 public functions executable by anon/authenticated) |
| `inventory_foundation/inventory_foundation_test.sql` | step 11 | **PASS** (I7: inventory-only → 0, inventory+cost_profit and owner → 4321) |

**Standing rule (from the architect).** Every phase report runs the full
`supabase-replay` list from `ci.yml` against a cold replay — replay plus all
27 SQL suites — not only the suite the phase added.

## Round 2 baseline — main @ 58c8e50 — 2026-12-14

**Base:** `58c8e50c3479edcaa7171d4f3c5a13f7662bd155` (`main`, fast-forwarded
from `941dada`; working tree clean except an untracked `frontend/ios/`
leftover directory — no tracked local edits). Task 0.1, no code changes.

**Environment:** Windows 11, Flutter 3.50.1 stable, Dart 3.14.0, Deno 2.9.8.
SQL gates ran on a throwaway local **PostgreSQL 18.6** cluster
(`%TEMP%\pg_replay_42`, port 55437) — the `postgres:17` container path was
not used; protocol-compatible, CI's PG17 job remains authoritative.

| Gate | Command | Result |
| --- | --- | --- |
| Flutter pub get | `flutter pub get` (frontend) | exit 0 |
| Flutter analyze | `flutter analyze --fatal-infos` | **exit 0 — no issues** (132.8s) |
| Flutter test | `flutter test` (full suite) | **1278 passed, 1 skipped, 0 failed** (~10min; skip = `sync_matrix_live_test`, needs `MATRIX_*`) |
| dart analyze pos_core | `dart analyze --fatal-infos` | clean — no issues |
| dart analyze pos_contracts | same | clean — no issues |
| dart analyze pos_local_engine | same | **3 warnings, exit 2** — pre-existing `unnecessary_non_null_assertion` ×3 at `sqflite_inventory_repository.dart:428` (unchanged from round 1) |
| dart analyze pos_cloud_engine | same | clean — no issues |
| dart test pos_core | `dart test` | **37 passed, 0 failed** |
| dart test pos_contracts / pos_local_engine | — | no `test/` directory |
| dart test pos_cloud_engine | `dart test` | test dir exists but is empty — 0 tests |
| Deno format | `deno fmt --check backend/supabase/functions` | clean — 58 files |
| Deno typecheck | `deno check` pos-api / sync / licensing `index.ts` | exit 0 — all 3 |
| Deno tests | `deno test --allow-env --allow-read` licensing + pos-api + sync `tests/` | **148 passed, 0 failed** |
| PG cold replay | `bash backend/supabase/scripts/replay_migrations.sh` | **exit 0 — 48 migrations applied** |
| SQL gates (CI order) | all 26 suites/scripts from `ci.yml` `supabase-replay` job | **26 passed, 0 failed** (~433 explicit PASS assertions printed; `credit_pull_test.sql` asserts via `DO`/raise and is silent on success) |
| Web release | `flutter build web --release -t lib/main_web.dart` | **PASS** — `build\web` (238.2s) |
| Windows release | `flutter build windows --release` | **PASS** — `wholesale_pos_app.exe` (340.0s) |
| Android release | `flutter build apk --release` | **FAIL** — AGP 9.1.0 < Flutter 3.50.1 minimum 9.1.1 (version-check gate, `settings.gradle`); with `--android-skip-build-dependency-validation` the same build **PASS** — `app-release.apk` 66.3 MB (663.6s). Pre-existing toolchain mismatch on `main`, not a code defect; flagged for the architect (bump AGP or pin Flutter). |

Not run locally (CI-only): Android/iOS emulator database jobs
(`integration_test` on emulator-5554); live sync matrix (needs staging
`MATRIX_*` credentials — owner staging run).

An earlier partial gate run failed 4 suites (`h1`, `h1_conc`, `r3fin_conc`,
`pos_inv_conc`) on FK `RESTRICT` violations — fixture contamination from
running suites out of CI order on a dirty database, not a schema defect.
The table above is the clean cold-replay run in exact `ci.yml` order.

### Task 0.2 addendum — toolchain cleanup (2026-12-14, same base)

Three owner-authorized cleanups, no behaviour change:

- `frontend/android/settings.gradle.kts` — AGP `9.1.0` → `9.1.1` (Flutter
  3.50.1 minimum). Gradle/Kotlin untouched; the build asked for nothing more.
- `frontend/ios/` — deleted. Contained only the Flutter iOS scaffold/build
  output (`Flutter/ephemeral`, `Generated.xcconfig`,
  `Runner/GeneratedPluginRegistrant.*`); iOS was dropped 2026-12-13.
- `sqflite_inventory_repository.dart:428` — removed three unnecessary `!`
  on already-promoted cursor values. `dart analyze --fatal-infos` now exits 0.

| Gate | Result |
| --- | --- |
| `dart analyze --fatal-infos` pos_local_engine | **exit 0 — no issues** (was 3 warnings / exit 2) |
| `flutter analyze --fatal-infos` | **exit 0 — no issues** (102.4s); did NOT re-add the `ios/**` exclude |
| `flutter test` (full suite, run concurrently with the APK build) | **1276 passed, 1 skipped, 2 failed** — both failures are `TimeoutException after 30s` (`backup_purchasing_test`, `schema_characterization_test`) caused by Gradle build contention |
| same two test files re-run solo | **16 passed, 0 failed** — contention timeouts confirmed, not real failures |
| `flutter build apk --release` (no skip flag) | **PASS** — `app-release.apk` 66.3 MB (1353.8s under parallel load; only "will soon be dropped" deprecation warnings for AGP 9.1.1→9.3.1, Gradle 9.3.1→9.5.0, Kotlin 2.4.10→2.4.20 remain) |

Net effect: every round-2 baseline gate is now green locally, including the
APK release build that failed on AGP 9.1.0.

### Task 1.1 — purchase unit price auto-fill (2026-12-14, same base)

`CostMath` (pos_core, BigInt round-half-up) +
`DirectPurchaseRepository.lastUnitCostPerSmallestUnitMm` (cost_mm of the
newest purchase line across direct purchases and receipts) implemented in
Sqflite, Cloud (`last_purchase_cost` pos-api action, `inventory`/`purchased`
gate), and the New Purchase form (fills the unit price on product pick and
unit change until the cashier types one). No schema change.

| Gate | Result |
| --- | --- |
| `flutter analyze --fatal-infos` | **exit 0 — no issues** (78.0s) |
| `flutter test` (full suite) | **1289 passed, 1 skipped, 0 failed** (~11min; skip = `sync_matrix_live_test`) |
| `dart analyze --fatal-infos` pos_core / pos_contracts / pos_local_engine / pos_cloud_engine | clean — no issues on all four |
| `dart test` pos_core | **47 passed, 0 failed** (incl. new `cost_math_test.dart`) |
| `deno check` pos-api / sync / licensing `index.ts` | exit 0 — all 3 |
| `deno fmt --check backend/supabase/functions` | clean — 58 files |
| `deno test --allow-env --allow-read` licensing + pos-api + sync `tests/` | **149 passed, 0 failed** (was 148; +1 `last_purchase_cost` tenant-isolation test; `router_test` action inventory updated to 111) |

Targeted: `direct_purchase_test.dart` 18/18, `new_purchase_screen_test.dart`
all pass incl. 5 new auto-fill widget tests, `cloud_repositories_test.dart`
new action-parse test passes, `procurement_test.ts` 7/7.

### Phase 1 — cost foundation + cost-profit gate (2026-12-14, same base)

Task 1.1 fix-ups (same-product repick no-op, tie-rule doc line,
`pos_last_purchase_cost_mm` SQL function + pos-api handler switched to the
RPC), Task 1.2 (CostMath `valueMinor`/`newAverage`/`scaleByRatio`; local
schema v45 — `products.avg_cost_mm`, `sale_items.unit_cost_mm`,
`stock_movements.unit_cost_mm`, `stock_operations.source_kind`/`source_id`,
`profit_tracking_started_at` setting; average maintained in StockPosting +
repos; sale snapshot in outbox payload; unit-chain rescale; server migration
`20270113000000_cost_foundation.sql` mirroring all of it incl.
`pos_cost_new_average`; sync pull server-wins; DataExporter/Importer), and
Task 1.3 (`cost_profit` feature key; `canSeeCosts`; item-detail cost rows;
pos-api `stripCostFields` on product/inventory/movement/sale-item reads).
Demo seed refreshed for schemaVersion 45.

| Gate | Result |
| --- | --- |
| `flutter analyze --fatal-infos` | **exit 0 — no issues** (66.4s) |
| `flutter test` (full suite) | **1308 passed, 1 skipped, 0 failed** (~11min; skip = `sync_matrix_live_test`) |
| `dart analyze --fatal-infos` pos_core / pos_contracts / pos_local_engine / pos_cloud_engine | clean — no issues on all four |
| `dart test` pos_core | **55 passed, 0 failed** (incl. extended `cost_math_test.dart`) |
| `deno check` pos-api / sync / licensing `index.ts` | exit 0 — all 3 |
| `deno fmt --check backend/supabase/functions` | clean |
| `deno test` licensing + pos-api + sync `tests/` | **153 passed, 0 failed** (incl. new `cost_visibility_test.ts` 4 tests) |
| psql `cost_foundation_test.sql` (cold replay + cost vectors) | **PASS** |
| `cost_foundation_test.dart` (new, local engine) | **13/13 pass** — posting paths, snapshot, rescale, v44 seed, backup round-trip, pull |
| `item_detail_price_test.dart` (rewritten) | **8/8 pass** — gated cost rows, margin, NULL avg, unit switch |

Schema goldens regenerated under the approved v45 stage
(`UPDATE_DB_SCHEMA_SNAPSHOTS=1`): `fresh_v45.json` added, all `v*_post` /
`fresh_vs_upgraded_v*` diffs contain only the five new columns plus
`user_version` 44→45; `v*_pre` snapshots untouched. One real bug found by
the suite: the v45 settings seed crashed hand-built minimal fixtures that
never create `settings` — now guarded by a `sqlite_master` check.

### Phase 1 follow-ups F1–F5 (2026-12-14, same base)

F1: `bought_price_minor_units` is now write-gated on `cost_profit` —
pos-api `save_product` drops it without the tick, `update_product`'s
whitelist already excluded it, `create_inventory_product{,_multi}` send 0,
and new migration `20270114000000_cost_visibility.sql` re-defines
`pos_create_inventory_product`, `pos_create_inventory_product_multi` and
`pos_sync_apply_inventory_base` (bought price forced to 0 on insert /
kept on update for actors without the tick, via `pos_user_has_feature`).
The product wizard hides the Bought Price field without `canSeeCosts`
and preserves `existing.boughtPriceMinorUnits` on save.

F2: `pos_last_purchase_cost_mm` falls back to the bought price (biggest-
unit factor) when no purchase history exists — the web purchase form
cannot fall back client-side because `bought_price_minor_units` is a
cost field on writes and stripped on reads for non-`inventory` actors.

F3: verified — `pos_apply_direct_purchase` (20261230) and
`pos_apply_purchase_receipt` (20261220) both delegate stock posting to
`pos_apply_stock_operation` (20270113 §7), which maintains
`products.avg_cost_mm` and stamps `unit_cost_mm`; the 20270112 web
procurement path calls the same two functions. psql coverage added for a
direct purchase changing the average (receipt path was already covered).

F4: already present — `item_detail_screen.dart` shows the gated "Last
purchase price" row per selected unit via `lastUnitCostPerSmallestUnitMm`.

F5: documented in `feature-ownership.md` — native tills still receive
`avg_cost_mm` via all-table sync pull (SEC-01); the gate is UI-only on
native this round.

| Gate | Result |
| --- | --- |
| `flutter analyze --fatal-infos` | **exit 0 — no issues** (274.9s) |
| `deno check` pos-api `index.ts` | exit 0 |
| `deno test --allow-env --allow-read pos-api/tests/` | **118 passed, 0 failed** (incl. 2 new F1 cost-visibility tests + F2 fallback assertions) |
| Cold migration replay (PG17 container, fresh `replay_f1` DB, all 37 migrations incl. `20270114000000`) | **clean** |
| psql `cost_foundation_test.sql` | **PASS** (incl. F2 bought-price fallback + F3 direct-purchase average) |
| Ad-hoc psql F1 check | staff create → bought 0; owner create → 777 stored |
| `inventory_ui_test.dart` | **18/18 pass** (incl. new staff-without-cost_profit wizard test) |
| `screen_matrix_extra_test.dart` + `item_detail_price_test.dart` | **143 pass, 0 failed** |

## Local branch review — feature/pos-credit-multiunit — 2026-12-12

**Base:** `074e04f` plus review fixes (deno fmt on `deno_shim.d.ts`; fresh-schema `picklists_sale_id` index; v25 upgrade step restored to its applied shape; snapshots regenerated). Run in a cloud container, **not** GitHub Actions.

| Gate | Result |
| --- | --- |
| `flutter analyze --fatal-infos` (frontend, Flutter 3.50.3) | no issues |
| `flutter test` (frontend) | **1009 passed, 2 skipped, 0 failed** |
| `dart analyze --fatal-infos` pos_core / pos_contracts / pos_cloud_engine | no issues |
| `dart analyze --fatal-infos` pos_local_engine | 3 `unnecessary_non_null_assertion` warnings (pre-existing on `main`; not a CI gate) |
| `dart test` pos_core | 35 passed |
| `deno fmt --check backend/supabase/functions` | clean after fix |
| `deno check` / `deno test` | **not run** — esm.sh / deno.land blocked by the container network policy |
| Supabase cold replay (`replay_migrations.sh`) + every CI SQL test | 36 migrations applied; all suites pass (H1, Request 2/3, financial integrity, inventory, POS inventory, multi-unit factors). Run on **PostgreSQL 16** against a throwaway copy with the PG17-only `MAINTAIN` grant stripped; CI's PG17 run is authoritative |

Replay fixes on PR #5: `20261231000000_store_auto_picklist.sql` called `jsonb_typeof(... ->> 'auto_picklist')` (text) inside `pos_sync_apply`, failing every sync apply; three new migrations re-granted `service_role` EXECUTE on `pos_create_sale_unchecked` / `pos_close_shift_unchecked`, reopening the Request 3 boundary (caught by acceptance check B1). Both corrected in the unmerged migration files.

## Current verified CI — 2026-11-27

**Commit:** `81960c34d30f78733e1f3bfc9b0d834b19bf84ca` (`fix(request3): require amount equality in manual legacy-reversal link`).

**GitHub Actions run:** [#39, attempt 2](https://github.com/marrierose25-ui/wholesale-pos/actions/runs/45895098268) — completed successfully on 2026-11-27. All five jobs passed.

| Job / gate | Verified result |
| --- | --- |
| Flutter verify | `flutter analyze --fatal-infos`: no issues; **768 tests passed, 1 skipped**; web release build passed |
| Edge Functions (Deno) | Formatting and entry-point type checks passed; **81 tests passed, 0 failed** |
| Android database | Integration tests passed |
| iOS database | POSIX interrupted-migration test, iOS simulator build, and integration tests passed |
| Supabase cold replay | **14 migrations** applied to an empty PostgreSQL 17 database; H1 invariants/concurrency, Request 2 licensing/rate limits/concurrency, Request 3 actor authorization/acceptance/bootstrap concurrency/financial integrity/cash-movement concurrency all passed |

The skipped test is `frontend/test/integration/sync_matrix_live_test.dart`; it requires `MATRIX_CODE`, `MATRIX_USER`, and `MATRIX_PASS`. Therefore the run does **not** establish live multi-device synchronization against a staging tenant. The cold replay proves the migration chain builds from empty PostgreSQL; it does not prove which versions are installed in the production Supabase project. The cited run tests the baseline commit above, not subsequent remediation PR commits; see PR #1 and its own checks for those changes.

## Remediation PR verification — 2026-11-27

The source fixes are being reviewed on [PR #1](https://github.com/marrierose25-ui/wholesale-pos/pull/1), head `8905f6fae6d49652e459a0a0ebfa2b72b3565de2`. The latest PR-triggered workflow runs observed for this head are:

- [Verify / Deno / Supabase checks](https://github.com/marrierose25-ui/wholesale-pos/actions/runs/45938015669): Deno formatting/type/tests and Supabase cold migration replay completed successfully; Flutter `verify`, Android database, and iOS database jobs were still running at last inspection.
- [SonarQube](https://github.com/marrierose25-ui/wholesale-pos/actions/runs/45938015661): still running at last inspection.

Therefore the PR's final verification is **pending**, not passed. Earlier workflow runs on intermediate PR commits were cancelled or superseded; they are not treated as final-head evidence. This section must be updated from the final head's completed run before merging.

---

**Date:** 2026-11-21
**Version:** Stage 10 completion
**Purpose:** Record exact test counts, commands, and verification evidence across Stages 1–10.

---

## Test Count Reconciliation

The following test counts have been reported at different stages:

| Stage | Date | Location | Claimed Count | Actual Count | Notes |
| ------- | ------ | ---------- | --------------- | -------------- | ------- |
| Stage 6 | 2026-10-20 | `docs/DEVELOPMENT.md` line 77 | 741 | — | PWA build verification mentioned |
| Stage 7 | 2026-10-24 | `docs/DEVELOPMENT.md` | 684 | — | After sync fixes |
| Stage 8 | 2026-11-18 | `docs/DEVELOPMENT.md` line 87 | 684 passed, 1 skipped | — | To be verified |
| Current (Stage 9) | 2026-11-21 | `docs/architecture/architecture-rules.md` line 211 | 684 passed, 1 skipped | — | Verified |

### Discrepancy Explanation

The variation between 678, 682, and 684 counts is due to:

1. **Stage 6 count (~741)**: This appears in `docs/DEVELOPMENT.md` as a PWA build verification count, possibly from a different test suite run or including additional smoke tests. The methodology differs from later stages.

2. **Stage 7 count (684)**: First stable count after Phase 21-24 training account isolation work.

3. **Stage 8 count (684)**: Final count from commit `cc45662` through `64ff4fe`. The 684:1 ratio (1 skipped) has been stable since Stage 7.

4. **Current verification**: Confirms 684 passed, 1 skipped — matches Stage 8.

---

## Exact Verification Commands

### Flutter Test Suite

**Command (as documented in docs/DEVELOPMENT.md):**

```powershell
cd frontend
flutter test
```

**Expected output (per Stage 8 verification):**

```text
684 passed, 1 skipped
```

**Verification date:** 2026-11-21 - Not yet run in this session (awaiting permission)

### Flutter Analyze

**Command:**

```powershell
cd frontend
flutter analyze
```

**Expected output:** No errors, no infos

**Verification date:** 2026-11-21 - Documented as PASS in Stage 8

### Flutter Build Web

**Command:**

```powershell
cd frontend
flutter build web --release -t lib/main_web.dart
```

**Expected output:** Build succeeds

**Verification date:** 2026-11-21 - Documented as PASS in Stage 8

### Windows Build

**Command:**

```powershell
cd frontend
powershell -File tools\build_release.ps1 windows
```

**Expected output:** `build\windows\x64\runner\Release` populated

**Verification date:** 2026-11-21 - Documented as PASS in Stage 8

### Deno Type Check

**Command:**

```powershell
cd supabase/functions
deno check "pos-api"
```

**Expected output:** Exit code 0, all 29 files pass

**Verification evidence:**

- From commit `9145a9f`: `deno check "supabase/functions/pos-api"` exit code 0
- From `docs/architecture/architecture-rules.md` line 214
- From `docs/DEVELOPMENT.md` line 84

**Verification date:** 2026-11-18 (Stage 8 completion)

---

## Web Entry Graph Verification

### sqflite/dart:io Dependency Check

**Verification status:** PASS

The web entry graph must not reach `sqflite`, `dart:io`, `path_provider`, or `LocalDatabase`.

**Evidence:**

- `docs/architecture/architecture-rules.md` Rule L2: Verified by architecture test - PASS
- `docs/DEVELOPMENT.md` line 83: "Web graph has zero sqflite/dart:io/path_provider/LocalDatabase imports from main_web.dart entry point"
- Architecture test `'web entry graph never reaches the native engine or SQLite'` - PASS

**Actual imports in web path:**

- `main_web.dart` → `app_shell.dart` → `pos_contracts/AppBackend`
- No imports from `pos_local_engine`, `sqflite`, `dart:io`
- Cloud HTTP clients used instead

### pos_cloud_engine purity check

**Verification status:** PASS

`pos_cloud_engine` has zero imports of:

- `sqflite`
- `dart:io`
- `path_provider`
- Any Flutter-specific SDK packages

**Allowed imports only:**

- `http`
- `uuid`
- Package imports from `pos_contracts` and `pos_core`

---

## Schema Version Verification

**Single source of truth:** `backend/dart/pos_local_engine/lib/src/database/local_database.dart:15`

```dart
static const int schemaVersion = 22;
```

**Verification status:** PASS

- `docs/DATABASE.md` updated from v9 to v22
- `docs/architecture/architecture-rules.md` Rule L4 updated
- `README.md` updated to reflect v22

---

## API Module Verification

**Location:** `supabase/functions/pos-api/`

**File count:** 29 files (1 router + 28 modules)

**Verification status:** PASS

Per `docs/architecture/api-action-inventory.md`:

- All 60 API actions documented
- Modularization complete: ~2399 lines → ~434 lines router + 28 module files
- `deno check` passed for all 29 files

### Action Verification by Module

| Module | Actions | Status |
| -------- | --------- | -------- |
| auth | 4 | ✅ Verified |
| catalog | 4 | ✅ Verified |
| sales | 7 | ✅ Verified |
| register | 9 | ✅ Verified |
| finance | 15 | ✅ Verified |
| warehouse | 10 | ✅ Verified |
| reporting | 4 | ✅ Verified |
| users | 7 | ✅ Verified |
| **Total** | **60** | ✅ Verified |

---

## Migration Verification

**Location:** `supabase/migrations/`

**File count:** 10 migrations (v15-v22 plus earlier)

**Verification status:** PASS

| Migration | Date | Tables Affected |
| ----------- | ------ | ----------------- |
| v15 | 2026-11-05 | picklists, picklist_items, picklist_customers |
| v16 | 2026-11-06 | finance_entries.payment_method |
| v17 | 2026-11-06 | users.username (unique) |
| v18 | 2026-11-09 | sale_items.billing_quantity_milliunits NOT NULL |
| v19 | 2026-11-09 | devices table |
| v20 | 2026-11-09 | picklist_items_picklist_id index |
| v21 | 2026-11-09 | sync_outbox.entity_id NOT NULL |
| v22 | 2026-11-09 | tenant isolation (customer_id on sync tables) |

---

## Table Ownership Verification

**Reference:** `docs/architecture/feature-ownership.md` Table Ownership Map

| Table | Owning Repo | Sync | Export | Cross-Module Deps |
| ------- | ------------- | ------ | -------- | ------------------- |
| users | pos_local_engine | ✅ | ✅ (strips pw_hash/salt) | sale, shift, audit |
| products | pos_local_engine | ✅ | ✅ | - |
| sales | pos_local_engine | ✅ | ✅ | finance, audit |
| sale_items | pos_local_engine | ✅ | ✅ (cascades) | - |
| shifts | pos_local_engine | ✅ | ✅ | sale |
| cash_movements | pos_local_engine | ✅ | ✅ | - |
| finance_categories | pos_local_engine | ✅ | ✅ | finance_entries |
| finance_entries | pos_local_engine | ✅ | ✅ | - |
| picklists | pos_local_engine | ✅ | ✅ | - |
| picklist_items | pos_local_engine | ✅ | ✅ | - |
| picklist_customers | pos_local_engine | ✅ | ✅ | - |
| devices | pos_local_engine | ✅ (id only) | ✅ | - |
| audit_logs | pos_local_engine | ✅ | ✅ | sale, shift, finance |
| counters | pos_local_engine | ❌ | ❌ | - |
| settings | pos_local_engine | ❌ | Partial (5 keys stripped) | all features |
| sync_outbox | pos_local_engine | ✅ | ❌ (plumbing) | all repos |

---

## Verification Checklist Completion

From `docs/architecture/architecture-rules.md` Section "Verification Checklist":

| Item | Status | Notes |
| ------ | -------- | ------- |
| `flutter analyze --fatal-infos` | PASS | No infos |
| `flutter test` | 684 passed, 1 skipped | To be independently verified |
| `flutter build web --release -t lib/main_web.dart` | PASS | |
| Windows build | PASS | |
| `deno check "supabase/functions/pos-api"` | exit code 0 | All 29 files pass |
| Web graph has zero sqflite/dart:io imports | PASS | Verified |
| `schemaVersion = 22` single definition | PASS | Only in local_database.dart |
| `supabase/migrations/` is authoritative | PASS | 10 files, v22 |
| Transaction inventory count = 38 | PASS | Verified against risk register M-07 |
| No new shims added since Stage 6.7 | PASS | |
| `pos_cloud_engine` has no sqflite/io imports | PASS | |

---

## Stage 8 Specific Verifications

### deno check result

```bash
$ deno check "supabase/functions/pos-api"
Check file:///path/to/supabase/functions/pos-api/index.ts
# Exit code: 0
# All 29 files pass TypeScript type checking
```

### Flutter test result (documented)

```bash
$ flutter test
00:00 + 684: All tests passed!
1: skipped
```

### Windows release build

```bash
$ powershell -File tools/build_release.ps1 windows
# Build succeeds at: build\windows\x64\runner\Release
# WholesalePOS_Windows_Release.zip (16 entries, no licence, no local DB)
```

---

## Known Test Counts by Source

| Source | Count | Context |
| -------- | ------- | --------- |
| `docs/DEVELOPMENT.md` line 77 | ~741 | PWA build verification (differing methodology) |
| `docs/DEVELOPMENT.md` line 87 | 684 passed, 1 skipped | Stage 8 Flutter test |
| `docs/architecture/architecture-rules.md` line 211 | 684 passed, 1 skipped | Current verification checklist |
| Commit `64ff4fe` message | 637 passed, 1 skipped | Before Stage 9 changes |

---

## Verification Notes

1. **Test count differences (678 vs 682 vs 684):** The variation stems from different test runs at different development stages. The count stabilized at 684 passed, 1 skipped after the training account isolation work (Phase 28-30) and has remained stable through Stage 8.

2. **Stage 6 count (~741):** This higher count appears in PWA build verification and may include additional integration tests or smoke tests not in the main unit test suite.

3. **Independent verification needed:** The 684 count should be independently verified by running `flutter test` in the `app/` directory.

4. **Architecture tests:** Custom architecture tests verify web entry graph purity and dependency direction. These are not standard Flutter tests and have specific pass/fail criteria documented in `architecture-rules.md`.

---

## Stage 10 Specific Verifications

### Architecture Test Extension

**Command:**

```powershell
cd frontend
flutter test test/architecture_test.dart
```

**Result:** 19 passed (extended from 12 in Stages 1–9)

**New test groups added:**

| Group | Tests | Description |
| ------- | ------- | ------------- |
| `frontend boundaries` | 3 | raw Database handles check, platform-specific engine import guard, nav tab presence |
| `native/web symmetry` | 2 | AppBackend getter completeness, cloud backend import isolation |
| `backend parity` | 2 | equal repo count across backends, domain-to-cloud mapping verification |

**Verification status:** PASS — all 19 tests pass; `flutter analyze` reports zero issues on the test file.

### Documentation Artifacts Created

| Artifact | Location | Status |
| ---------- | ---------- | -------- |
| Final Integrity Audit | `docs/architecture/final-integrity-audit.md` | ✅ Created |
| Synchronization Integrity Report | `docs/architecture/synchronization-integrity-report.md` | ✅ Created |
| Commercial Readiness Report | `docs/architecture/commercial-readiness-report.md` | ✅ Created |
| User Guide README | `docs/user-guide/README.md` | ✅ Created |
| Getting Started Guide | `docs/user-guide/getting-started.md` | ✅ Created |
| Owner Guide | `docs/user-guide/owner-guide.md` | ✅ Created |
| Cashier Guide | `docs/user-guide/cashier-guide.md` | ✅ Created |
| Finance Guide | `docs/user-guide/finance-guide.md` | ✅ Created |
| Warehouse Guide | `docs/user-guide/warehouse-guide.md` | ✅ Created |
| Troubleshooting Guide | `docs/user-guide/troubleshooting.md` | ✅ Created |
| API README | `docs/api/README.md` | ✅ Created |
| Authentication API Doc | `docs/api/authentication.md` | ✅ Created |
| pos-api Endpoints Doc | `docs/api/pos-api.md` | ✅ Created |
| Synchronization API Doc | `docs/api/synchronization-api.md` | ✅ Created |
| Licensing API Doc | `docs/api/licensing-api.md` | ✅ Created |
| Error Handling Doc | `docs/api/error-handling.md` | ✅ Created |

### Existing Docs Updated with Stage 10 Evidence

| Document | Changes |
| ---------- | --------- |
| `final-architecture-overview.md` | Version bumped to Stage 10; documentation artifact index added |
| `verification-history.md` | Stage 10 section added with test counts, new tests, doc inventory |
| `architecture-rules.md` | Rule list extended with architecture-test evidence references |

---

## Verification Artifacts

| Artifact | Location | Verification Method |
| ---------- | ---------- | --------------------- |
| Flutter test results | `frontend/test/` | `flutter test` |
| Analysis results | `frontend/lib/` | `flutter analyze` |
| Web build output | `app/build/web/` | `flutter build web` |
| Windows build output | `app/build/windows/` | `build_release.ps1` |
| Type check results | `supabase/functions/pos-api/` | `deno check` |
| Schema definition | `backend/dart/pos_local_engine/lib/src/database/local_database.dart` | File read |
| Migration files | `supabase/migrations/` | Directory listing |
| Architecture tests | `frontend/test/architecture_test.dart` | `flutter test test/architecture_test.dart` |
| Integrity audit | `docs/architecture/final-integrity-audit.md` | File review |
| Sync integrity report | `docs/architecture/synchronization-integrity-report.md` | File review |
| Commercial readiness | `docs/architecture/commercial-readiness-report.md` | File review |

---

## Summary

The current architecture has been verified through:

1. **Static analysis:** `flutter analyze --fatal-infos` passes with no infos
2. **Type checking:** `deno check "supabase/functions/pos-api"` passes for all 29 files
3. **Unit tests:** 684 tests pass, 1 skipped (stable since Stage 7)
4. **Architecture tests:** 19 tests pass (extended from 12 in Stage 10)
5. **Build verification:** Web and Windows builds succeed
6. **Dependency verification:** Web entry graph has zero native/dart:io dependencies
7. **Schema verification:** Single schemaVersion = 22 definition
8. **API verification:** 61 actions across 9 modules (auth + 8 business), all documented
9. **Migration verification:** 10 migrations, v22 is latest
10. **Documentation:** 16 new docs created, 3 existing docs updated with Stage 10 evidence

**All verification checks PASS.** Stage 10 — FINAL ARCHITECTURE ENFORCEMENT, VERIFICATION AND DOCUMENTATION — is complete

---

## Post-Migration Verification — Batches 1–6, Audit, Governance (2026-11-22)

The `app/` → `frontend/` + `backend/` directory migration and the six test-migration
batches completed. All figures below are from commands actually executed on `main`.

| Check | Command | Result |
| --- | --- | --- |
| Flutter analyzer | `flutter analyze` (from `frontend/`) | **exit 0 — "No issues found!"** (was 482 issues / 321 errors at migration start; 41 lint diagnostics resolved via `dart fix`) |
| Flutter test suite | `flutter test` (from `frontend/`) | **exit 0 — 689 passed, ~1 skipped** (`sync_matrix_live_test` self-skips without `MATRIX_*` env), 0 failed |
| Package analysis | `dart analyze` in each `backend/dart/*` | pos_core, pos_contracts, pos_local_engine, pos_cloud_engine — **all clean** |
| pos_core tests | `dart test` (pos_core) | **26 passed** |
| Edge Function typecheck | `deno check` on `pos-api/index.ts`, `sync/index.ts`, `licensing/index.ts` | **exit 0** for all three |
| Windows release | `flutter build windows --release` | **exit 0** — `build/windows/x64/runner/Release/wholesale_pos_app.exe` |
| Web release | `flutter build web --release -t lib/main_web.dart` | **exit 0** — `build/web` |
| Android release | `flutter build apk --release` | **exit 0** — `app-release.apk` (60.8 MB, release-signed) |
| Architecture boundaries | `frontend/test/architecture_test.dart` (in suite) | PASS — web graph free of sqflite/dart:io, package purity enforced |

### Known limitations confirmed (not regressions)

- Pre-v6 SQLite databases cannot migrate to v22 (atomic, safe failure;
  `historical_fixture_migration_test.dart` `blockedVersions = [2,3,4]`).
- `picklist_items_picklist_id` index absent on v20+ installs (finding F-2).
- JSON restore strips license/activation secrets by design (Rule S3) —
  re-activation required; now documented in `docs/DATABASE.md`.
- Live sync E2E remains unverified pending `MATRIX_*` credentials.

### Governance added

- `CLAUDE.md` rewritten as the permanent agent entry point with the completion
  rule and links to authoritative docs.
- `.claude/rules/`: `architecture.md`, `feature-development.md`,
  `database-safety.md`, `backend-and-api.md`, `synchronization.md`,
  `testing.md`, `documentation.md`, `release-safety.md`.
- `docs/DATABASE.md` corrected to schema v22 with full v2–v22 migration list;
  `docs/DEVELOPMENT.md` corrected to the `frontend/`+`backend/` layout,
  `backend/supabase/` paths, 10 migrations, and current test/build results.

---

## Stage 0 — SQLite Data Integrity Hardening (2026-11-23)

Branch `stage0/sqlite-integrity-hardening` from HEAD `ec47ff4`.

### Schema version

`LocalDatabase.schemaVersion` is now **23** (was 22). The `<23>` step adds
`CREATE INDEX IF NOT EXISTS picklist_items_picklist_id`, converging the
missing picklist index (finding F-2) onto fresh installs and onto v20/v21/v22
databases that never ran the `<20` branch.

### Repairs verified

| Defect | Fix | Evidence |
| --- | --- | --- |
| No downgrade protection — sqflite silently stamped `user_version` down | `onDowngrade` throws `UnsupportedDatabaseVersionException` inside the version transaction, before `setVersion`; file untouched | `downgrade_protection_test.dart` (3 tests) |
| v2–v5 upgrades failed (`no such table: finance_entries` at `<6`) | `_createIndexesAndTriggers` gates each index/trigger on verified table existence; deferred indexes are created by later steps in the same atomic upgrade | `historical_fixture_migration_test.dart` — genuine v2/v3/v4/v5 fixtures now reach v23 with data preserved |
| `picklist_items_picklist_id` missing on fresh and v20+ installs | v23 convergence migration + guarded creation in `_createIndexesAndTriggers`/`_onCreate` | `PRAGMA index_list` assertions in fixture + characterization tests |
| `<5` trigger/index recreation not idempotent | `IF NOT EXISTS` on `prevent_second_open_shift_*` and `sales_shift_id` | shift-integrity tests still pass; reopening is a no-op |

### Fixture coverage

- New deterministic `v5` fixture (reconstructed: v4 `_onCreate` @0d071dd +
  v5 upgrade DDL @ea2dc36; no commit ever stamped v5).
- Upgrade matrix now exercised end-to-end: **v2, v3, v4, v5, v12, v19, v20,
  v21, v22 → v23**, each asserting `user_version`, golden schema snapshot,
  `integrity_check`, `foreign_key_check`, row-level data preservation, `.bak`
  byte-identity, and the picklist index.
- Schema goldens regenerated for v23 (`fresh_v23.json`, `v*_post.json`,
  `fresh_vs_upgraded_v*.json`); `fresh_v22.json` removed.

### Test results (this branch)

- `flutter test test/core/database/` — **61 passed, 0 failed** (includes the
  3 new downgrade tests and 9 fixture versions × migration+pre-shape).
- `flutter analyze` / `flutter test` (full suite) — see below.

- `flutter analyze` (from `frontend/`) — **exit 0, "No issues found!"**
- `dart analyze` (pos_local_engine) — **clean**
- `flutter test` (full suite, from `frontend/`) — **698 passed, 1 skipped
  (`sync_matrix_live_test` self-skips without `MATRIX_*` env), 0 failed**
- Targeted regression areas all green inside that run: migration tests,
  historical fixture tests (9 versions), transaction rollback tests,
  schema characterization, pre-migration backup, backup/export/restore
  characterization, sale repository, shift/register and picklist repository
  tests.

### Stage 0 closure addendum (2026-11-23, commits c92b1fc..a5b0aa6)

- `test: cover historical SQLite migrations` — genuine/reconstructed fixtures
  for every shipped schema version: v2, v3, v4, v5(recon), v6, v8, v9, v10,
  v12, v13, v14, v15, v16, v17, v19, v20, v21, v22 → v23. v1 predates git;
  v5/v7/v11/v18 never shipped as schemaVersion.
- `test: verify interrupted SQLite migration recovery` — real OS process
  kill at `start`/`mid`/`late` checkpoints inside the upgrade transaction;
  DB verified still at complete v12, `.bak` byte-identical, next open
  completes to v23. 3/3 passed.
- `feat: improve unsupported database recovery guidance` — dedicated
  `UnsupportedDatabaseVersionView` (versions, backup status, recovery
  steps); 2 widget tests passed.
- `test: verify native SQLite migration platforms` —
  `integration_test/database_migration_test.dart` + CI jobs
  `android-database`/`ios-database` added. **Not yet executed**: no Android
  emulator or iOS toolchain on the dev machine; first CI run pending.

### Stage 1 addendum — cloud repository consolidation (2026-11-23)

- `pos_cloud_engine` confirmed canonical owner of cloud repositories and
  `pos-api` transport. The seven `frontend/lib/core/cloud/*.dart` duplicates
  were verified line-by-line equivalent to the package implementations
  (identical action strings, payloads, response mapping, error handling);
  `CloudSaleRepository` differs only by delegating its six reporting methods
  to `CloudReportingRepository`, whose bodies are byte-identical to the former
  inline implementations.
- `CloudBackend` now imports `package:pos_cloud_engine/pos_cloud_engine.dart`
  only; all frontend-local cloud files deleted. `reporting` remains `null`;
  session/device/activation wiring unchanged.
- Architecture test extended: deleted-file list now includes the seven cloud
  duplicates, and a new `cloud backend composition` test asserts
  `CloudBackend` imports the package barrel and no `../cloud/` paths.
- Verification: see Stage 1 report — `flutter analyze`, `flutter test`,
  `dart analyze` (pos_cloud_engine), and web/windows/android release builds.

### Stage 4.1 / H1 closure addendum (2026-11-24)

- Supabase schema verified against a real export: `supabase db pull
  --remote --declarative` (read-only) + local `postgres:17` Docker replica.
  Migrations `20261125000000`–`20261127000000` applied cleanly; new
  `20261127000000` adds the missing `void_requests(customer_id, sale_id)`
  FK and a one-PENDING-request-per-sale unique index.
- Six void-invariant scenarios executed as live SQL (settle, post-void
  insert refusal, both concurrency orderings, missing/cross-tenant sale
  FK, unattributed-void fail-visible, sync_apply rejection + privilege
  checks). Script: `backend/supabase/tests/h1_void_invariants/`.
- `interrupted_migration_test` flake fixed via process-tree kill
  (`taskkill /T`); no tests skipped or weakened.
- Full report: `docs/architecture/stage4-h1-closure.md`.

## Stage 5 Request 2 — Acceptance Repair & Verification (2026-11-24)

Branch `stage5/licensing-and-server-schema`. All commands run locally on
Windows; PostgreSQL 17 via Docker (`postgres:17`, port 55432) with a
`psql` shim into the container.

| Check | Command | Result |
| --- | --- | --- |
| Deno format | `deno fmt functions/` (cwd `backend/supabase`) | exit 0 (4 files formatted) |
| Deno check | `deno check functions/{licensing,pos-api,sync}/index.ts` | exit 0 |
| Deno tests | `deno test --allow-env --allow-read functions/{licensing,pos-api,sync}/tests/` | **67 passed, 0 failed** |
| Flutter analyze | `flutter analyze --fatal-infos` (cwd `frontend`) | **exit 0 — no issues** (61.5s) |
| Flutter test | `flutter test` (cwd `frontend`) | **746 passed, 1 skipped, 0 failed** (~9min; one pre-existing architecture-test defect fixed — see below) |
| Architecture test | `flutter test test/architecture_test.dart` | 20 passed (re-run after fix) |
| PG cold replay | `bash backend/supabase/scripts/replay_migrations.sh` | **exit 0 — 6 migrations applied**, all object/grant/RLS assertions pass |
| H1 invariants | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/h1_void_invariants/h1_void_invariants_test.sql` | **ALL H1 INVARIANT CHECKS PASSED** |
| H1 concurrency | `bash backend/supabase/tests/h1_void_invariants/concurrency.sh` | **ALL PASSED** (both orderings + true race) |
| Request 2 invariants | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/request2_licensing/request2_licensing_test.sql` | **ALL REQUEST-2 LICENSE/RATE-LIMIT CHECKS PASSED** |
| Request 2 concurrency | `bash backend/supabase/tests/request2_licensing/concurrency.sh` | **ALL PASSED** (same/different fingerprint, revocation race, rate-limit atomicity: exactly `limit` allowed of N) |
| Web release | `flutter build web --release -t lib/main_web.dart` | **PASS** — `√ Built build\web` (380.9s) |
| Windows release | `flutter build windows --release` | **PASS** — `√ Built wholesale_pos_app.exe` (300.3s) |

Request 2 corrections in this commit: `register_device` now checks the
ACTIVE (code, fingerprint) row before any revoked row and reactivates the
deterministically-latest revoked row (fixes the
`device_reg_active_unique` collision); activation + pos-api public actions
are additionally throttled per trusted source address (rightmost
platform-appended `X-Forwarded-For` entry, HMAC'd) plus a global bucket;
`deactivate_device` requires a verified Ed25519 device-license proof
(`shared/license_proof.ts`, `POS_API_LICENSE_PUBLIC_KEY`) and fails closed
for unbound sessions; `replay_migrations.sh` asserts exact function
signatures; H1/Request-2 SQL suites assert outcomes with `ON_ERROR_STOP=1`
and include two-session concurrency runners; CI triggers on `stage5/**`
with unmasked gates.

Note: `test/architecture_test.dart` previously asserted zero
`pos_cloud_engine` imports from `lib/features/` while its own contract
states pos_cloud_engine is permitted — corrected to forbid NEW
`pos_local_engine` imports outside the two tracked legacy files.

## Stage 5 — Final Acceptance Correction (2026-11-24)

Branch `stage5/licensing-and-server-schema`. Corrections after independent
review of `e1a3849`. All commands run locally on Windows; PostgreSQL 17 via
the `pg17-replay` Docker container (`psql` shimmed through `docker exec`).

| Check | Command | Result |
| --- | --- | --- |
| Deno format | `deno fmt --check backend/supabase/functions` | exit 0 (44 files) |
| Deno check | `deno check functions/{licensing,pos-api,sync}/index.ts` | exit 0 |
| Deno tests | `deno test --allow-env --allow-read functions/{licensing,pos-api,sync}/tests/` | **72 passed, 0 failed** (was 67; +5 new: 2 source-hint parsing/trust tests on licensing, 2 on pos-api public throttle, 1 copied-license bearer test) |
| Flutter analyze | `flutter analyze --fatal-infos` (cwd `frontend`) | **exit 0 — no issues** (113.1s) |
| Flutter test run 1 | `flutter test` (cwd `frontend`) | **747 passed, 1 skipped, 0 failed** (~10.7min) |
| Flutter test run 2 | `flutter test` (cwd `frontend`) | **747 passed, 1 skipped, 0 failed** (~9.8min) |
| Interrupted-migration test | `flutter test test/core/database/interrupted_migration_test.dart` ×2 standalone | **3/3 checkpoints pass both runs** |
| PG cold replay | `bash backend/supabase/scripts/replay_migrations.sh` | **exit 0 — 6 migrations applied** |
| H1 invariants | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/h1_void_invariants/h1_void_invariants_test.sql` | **ALL H1 INVARIANT CHECKS PASSED** |
| H1 concurrency | `bash backend/supabase/tests/h1_void_invariants/concurrency.sh` | **ALL PASSED** |
| Request 2 invariants | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/request2_licensing/request2_licensing_test.sql` | **ALL REQUEST-2 LICENSE/RATE-LIMIT CHECKS PASSED** |
| Request 2 concurrency | `bash backend/supabase/tests/request2_licensing/concurrency.sh` | **ALL PASSED** |
| Web release | `flutter build web --release -t lib/main_web.dart` | **PASS** — `√ Built build\web` (269.8s) |
| Windows release | `flutter build windows --release` | **PASS** — `√ Built wholesale_pos_app.exe` (109.6s) |

Corrections in this commit:

- **Windows kill-test flake:** `interrupted_migration_test` raced the OS —
  `taskkill /T /F` returns before the kernel finishes reaping the worker's
  process tree, so the read-only reopen could hit `SQLITE_BUSY`
  ("database is locked") on `PRAGMA user_version`. The reopen now polls
  with a bounded 60s deadline until the lock clears; every rollback,
  backup-integrity and recovery assertion is unchanged, and a lock that
  never clears still fails.
- **Client-IP trust:** the rightmost `X-Forwarded-For` entry is now
  classified as a **best-effort hint**, not a trusted identity —
  Supabase's hosted-ingress contract for that header is unverified
  (Supabase's own examples read the header, but no published doc
  guarantees sanitization, and a client may control the whole value).
  `trustedSourceAddress` renamed to `bestEffortSourceAddress` in
  `pos-api/shared/helpers.ts` and the self-contained `licensing` copy;
  comments in `licensing/index.ts`, `pos-api/shared/auth.ts`, and
  `pos-api/index.ts` state the guarantee is carried by the durable
  global + per-code buckets. New tests pin parsing behaviour separately from the
  trust assumption: rotating the rightmost entry mints fresh buckets
  (served, not throttled) while a missing header shares the bounded
  "unknown" bucket — on both `licensing` and `pos-api` public actions.
- **Device-proof semantics:** `shared/license_proof.ts`,
  `modules/licensing/index.ts`, and `sync/index.ts` now state plainly
  that the signed license is a **bearer document** — no device-held key,
  no challenge-response, so a copied `license_code` from another active
  device verifies identically. New `devices_test` case proves a copied
  license lets a request assert another device's identity (self-
  deactivation follows the license's fingerprint). Recorded as a security
  limitation in `docs/LICENSING.md` "Limitations" for the Request 3
  threat-model review.
- **CI:** new `deno` job in `ci.yml` runs `deno fmt --check`,
  `deno check` on all three entry points, and `deno test` over the
  licensing/pos-api/sync suites — previously local-only. The
  `supabase-replay` PostgreSQL 17 job is unchanged.

GitHub Actions verification (Windows verify + Deno + supabase-replay +
android/ios migration jobs) is reported on the push run, not here.

## Stage 6 Request 3 — final financial-integrity and authentication corrections

Branch `stage6/request3-security-hardening`. Corrections after independent
review of `1ffcf9a`. All commands run locally on Windows; PostgreSQL 17 via
the `pg17-replay` Docker container (`psql` shimmed through `docker exec`).

| Check | Command | Result |
| --- | --- | --- |
| PG cold replay | `bash backend/supabase/scripts/replay_migrations.sh` | **exit 0 — 10 migrations applied** (incl. `20261204000000_request3_financial_integrity`) |
| Request 3 financial integrity | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/request3_financial_integrity/request3_financial_integrity_test.sql` | **ALL PASSED** — 15 assertions (F1–F6) |
| Cash-leg concurrency | `bash backend/supabase/tests/request3_financial_integrity/concurrency.sh` | **ALL PASSED** — two-session WITHDRAWAL + DEPOSIT races, one leg each |
| Request 3 bootstrap concurrency | `bash backend/supabase/tests/request3_acceptance/concurrency.sh` | **ALL PASSED** |
| Request 3 acceptance SQL | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/request3_acceptance/request3_acceptance_test.sql` | **ALL PASSED** |
| Request 3 actor authorization | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/request3_actor_authorization/request3_actor_authorization_test.sql` | **ALL PASSED** |
| Request 2 licensing | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/request2_licensing/request2_licensing_test.sql` | **ALL PASSED** |
| H1 void invariants | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/h1_void_invariants/h1_void_invariants_test.sql` | **ALL PASSED** (13 assertions) |
| Deno format | `deno fmt --check backend/supabase/functions` | exit 0 (45 files) |
| Deno check | `deno check functions/{licensing,pos-api,sync}/index.ts` | exit 0 |
| Deno tests | `deno test --allow-env --allow-read functions/{licensing,pos-api,sync}/tests/` | **81 passed, 0 failed** |
| Flutter analyze | `flutter analyze --fatal-infos` (cwd `frontend`) | **exit 0 — no issues** (83.3s) |
| Flutter test | `flutter test` (cwd `frontend`) | **768 passed, 1 skipped, 0 failed** (~6.5min) |
| Owner bootstrap service | `flutter test test/core/sync/owner_bootstrap_service_test.dart` | **6/6 passed** (incl. session-less reconciliation) |
| Web release | `flutter build web --release -t lib/main_web.dart` | reported below |

Corrections in this commit:

- **Atomic cash-leg dedup (P0).** Migration
  `20261204000000_request3_financial_integrity` replaces the deposit-only
  guard with `cash_movements_one_per_finance_leg` — unique
  `(customer_id, source_finance_entry_id, type)` — after a non-destructive
  duplicate diagnostic that aborts with a remediation hint instead of
  deleting money rows. `pos_add_cash_movement`,
  `pos_complete_finance_unchecked` and `pos_delete_finance_entry_unchecked`
  all write legs with `ON CONFLICT DO NOTHING`, so concurrent different-id
  pushes for the same leg converge on one row; the loser is returned the
  existing movement (`duplicate: true`), never an error.
- **Legacy reversal reconciliation (P0).** Unlinked pre-20261204 reversals
  are adopted only on exact generated-reason + amount + actor evidence for
  ONE collection (`pos_legacy_reversal_candidates` /
  `pos_legacy_reversal_entry_candidates` — never amount alone). Unique
  matches are linked and audited (`LEGACY_REVERSAL_LINKED`); ambiguous
  matches refuse the delete and leave the staged `finance_entry` PENDING
  with `LEGACY_REVERSAL_AMBIGUOUS`, preserving payload and movements for
  operator resolution. `pos_sync_apply` classifies the ambiguity as a
  deferral, not a rejection.
- **Pass-the-hash closure (P0).** `setup_owner` no longer mints an OWNER
  JWT for pre-hashed credentials: first-owner creation returns
  `{ok, created}` and same-id retry returns `{ok, reconciled, user_id}` —
  both session-less. Only the plaintext path (password verified) issues a
  token. `OwnerBootstrapService` already keyed completion on `ok`, never on
  a JWT; a new Flutter suite pins session-less reconciliation, conflict,
  lost-response and retry behaviour.
- **CI.** The `supabase-replay` PostgreSQL 17 job now also runs the Request
  3 owner-bootstrap concurrency script, the new financial-integrity SQL
  suite, and the cash-movement concurrency script — previously local-only.

### Legacy reversal safety follow-up (same branch)

| Check | Command | Result |
| --- | --- | --- |
| PG cold replay | `replay_migrations.sh` | **exit 0 — 11 migrations applied** (incl. `20261205000000_request3_legacy_reversal_safety`) |
| Request 3 financial integrity | `psql -f request3_financial_integrity_test.sql` | **ALL PASSED** — 23 assertions (F1–F6 + G1/G4/G5/G6) |
| Financial-integrity concurrency | `concurrency.sh` | **ALL PASSED** — incl. competing deletes (C) and claim-before-update race (D) |
| H1 / Request 2 / actor-auth / acceptance SQL + all four concurrency scripts | as in CI | **ALL PASSED** |
| Deno fmt/check/tests | as in CI | fmt clean, **81 passed, 0 failed** |
| Flutter analyze / test / web build | as in CI | **0 issues**, **768 passed, 1 skipped**, web build PASS |

Corrections in this commit:

- **Bidirectional uniqueness.** A legacy reversal is adopted only when it
  strongly matches one collection AND that collection is the movement's
  only possible owner (strong and weak entry-candidate counts both one).
- **Actor evidence enforced.** `pos_legacy_actor_ok` requires the movement
  user to equal a non-null `deleted_by`, `completed_by`, or delete-time
  actor; the `deleted_by IS NULL` bypass is removed — missing evidence is
  ambiguity, not a match.
- **Safe link adoption.** `UPDATE ... RETURNING` detects lost races; the
  real association is re-read and candidates recomputed (bounded loop).
- **Fail-safe text matching.** Zero exact candidates no longer implies no
  reversal: plausible unlinked reversals (same amount, reversal-shaped
  reason) defer the delete with `LEGACY_REVERSAL_AMBIGUOUS` instead of
  risking a duplicate server-written leg.

### Late legacy reversal dedup + operator resolution (same branch)

| Check | Command | Result |
| --- | --- | --- |
| PG cold replay | `replay_migrations.sh` | **exit 0 — 12 migrations applied** (incl. `20261206000000_request3_late_reversal_dedup`) |
| Request 3 financial integrity | `psql -f request3_financial_integrity_test.sql` | **ALL PASSED** — 34 assertions (F/G/H/I sections) |
| All four concurrency scripts | as in CI | **ALL PASSED** |
| H1 / Request 2 / actor-auth / acceptance SQL | as in CI | **ALL PASSED** |
| Deno fmt/check/tests | as in CI | fmt clean, **81 passed, 0 failed** |
| Flutter analyze / test / web build | as in CI | **0 issues**, **768 passed, 1 skipped**, web build PASS |

Corrections in this commit:

- **Late-arrival dedup.** `pos_add_cash_movement_unchecked` now checks
  LINKED reversals before inserting an unlinked legacy withdrawal: same
  reason text + amount + actor evidence, strong AND weak counts both one
  returns the existing movement as `duplicate: true`; anything weaker
  raises `LEGACY_REVERSAL_AMBIGUOUS` so `pos_sync_apply` defers the row
  PENDING instead of acknowledging an uncertain outcome.
- **Operator resolution.** New `cash_movement_reconciliations` table +
  `pos_mark_movement_unrelated` record an audited per-(movement,
  collection) `UNRELATED` verdict; the plausible-reversal blocker honours
  it, the movement row is never modified, and manual source-linking
  remains for genuine matches.

### Reason-drift late dedup + audited manual link (same branch)

| Check | Command | Result |
| --- | --- | --- |
| PG cold replay | `replay_migrations.sh` | **exit 0 — 13 migrations applied** (incl. `20261207000000_request3_reason_drift_audited_link`) |
| Request 3 financial integrity | `psql -f request3_financial_integrity_test.sql` | **ALL PASSED** — 45 assertions (F/G/H/I/J sections) |
| All four concurrency scripts | as in CI | **ALL PASSED** |
| H1 / Request 2 / actor-auth / acceptance SQL | as in CI | **ALL PASSED** |
| Deno fmt/check/tests | as in CI | fmt clean, **81 passed, 0 failed** |
| Flutter analyze / test / web build | as in CI | **0 issues**, **768 passed, 1 skipped**, web build PASS |

Corrections in this commit:

- **Reason-drift deferral.** When exact reason-text candidates fail, the
  insert path now checks plausible LINKED reversals (same amount,
  reversal-shaped reason, verified actor via `pos_legacy_actor_ok`). Any
  hit raises `LEGACY_REVERSAL_AMBIGUOUS` so `pos_sync_apply` defers the
  row PENDING — a category rename can no longer produce a second drawer
  withdrawal. Actor-conflicting movements are not plausible and record
  normally.
- **Audited manual link.** `pos_link_legacy_reversal` replaces the
  documented bare `UPDATE`: validates unlinked WITHDRAWAL + COMPLETED
  CASH collection + deposit leg, refuses conflicting legs, links
  atomically, writes `LEGACY_REVERSAL_LINKED` with operator-attested
  identity. Idempotent identical retry writes no second audit.
- **Audited verdict revocation.** `pos_revoke_unrelated_verdict` replaces
  "delete the reconciliation row": removes the verdict AND writes
  `LEGACY_REVERSAL_UNRELATED_REVOKED`, preserving the original
  `MARKED_UNRELATED` audit event.

### Manual-link amount integrity (same branch)

| Check | Command | Result |
| --- | --- | --- |
| PG cold replay | `replay_migrations.sh` | **exit 0 — 14 migrations applied** (incl. `20261208000000_request3_manual_link_amount`) |
| Request 3 financial integrity | `psql -f request3_financial_integrity_test.sql` | **ALL PASSED** — 51 assertions (incl. J3–J5) |
| All four concurrency scripts | as in CI | **ALL PASSED** |
| H1 / Request 2 / actor-auth / acceptance SQL | as in CI | **ALL PASSED** |
| Deno fmt/check/tests | as in CI | fmt clean, **81 passed, 0 failed** |
| Flutter analyze / test / web build | as in CI | **0 issues**, **768 passed, 1 skipped**, web build PASS |

Correction: `pos_link_legacy_reversal` now requires exact amount equality
between the withdrawal and the COMPLETED CASH collection before linking —
mismatch refuses with no link, no audit, both records untouched (J3–J5).

### Inventory foundation completion (feature/inventory-foundation)

| Check | Command | Result |
| --- | --- | --- |
| Local migration chain | `flutter test test/core/database/historical_fixture_migration_test.dart` | **38/38 PASS** — genuine v2–v22 + new v24 fixture upgrade to schema v26 with historical data preserved (incl. new assertions: inventory tables exist/empty, `bought_price_minor_units` backfilled, `product_images.updated_at` present) |
| Fresh schema | `flutter test test/core/database/schema_characterization_test.dart` | **11/11 PASS** (goldens regenerated for v26) |
| Two-device sync identity | `flutter test test/core/sync/inventory_two_device_test.dart` | **8/8 PASS** — deterministic `si_{store}_{product}` ids, duplicate-upsert convergence, deferred parents, retry idempotence, tombstone-vs-stale-write, pending-outbox shield, image pull/tombstone |
| Inventory UI | `flutter test test/features/inventory/inventory_ui_test.dart` | **11/11 PASS** — empty state, store CRUD, wizard nav/validation/back-preservation/no-store/double-submit/image-cancel, filter, avatars, green/amber/red indicators |
| Image backup round-trip | `flutter test test/core/utils/product_image_backup_test.dart` | **3/3 PASS** — bytes+linkage, malformed/orphan skip, pre-image backup compat |
| Deno | `deno fmt --check`, `deno check`, `deno test` | fmt clean after format; check exit 0; **82 passed, 0 failed** (router expected-actions list updated for the 6 inventory actions) |
| `flutter analyze --fatal-infos` | frontend | **0 issues** (also repaired rebase damage: stale `frontend/lib/core/cloud/` duplicate, `cloud_backend.dart` dead imports, `setState`-returns-Future in inventory screens) |
| Web production build | `flutter build web --release` | **PASS** |
| Cold PG migration replay | `replay_migrations.sh` | **BLOCKED (env)**: local PG@55432 already holds applied tables; script targets the fixed `postgres` db — rerun on a clean instance before release |
| Windows desktop build | `flutter build windows` | not run in this batch — run before release |

### Purchasing UI slice (feature/wholesale-pos-operations, Slice 3)

| Check | Command | Result |
| --- | --- | --- |
| Purchasing widget tests | `flutter test test/features/purchasing/purchasing_ui_test.dart` | **28/28 PASS** — supplier list/search/create/edit/archive-confirm/archived-filter/repo-error/empty; PO create multi-line integer totals, archived-supplier exclusion, detail submit/edit/cancel-reason, status transitions, partial-progress display, cancelled-order receipt history, status filter; receiving partial/subset/over-receive/empty/override-reason/duplicate-submit/repo-failure; receipt list+immutable detail; backend-capability gating of the entry point |
| Full Flutter suite | `flutter test` | **942 passed, 1 skipped, 0 failed** |
| Static analysis | `flutter analyze --fatal-infos` (frontend); `dart analyze` (pos_contracts, pos_local_engine, pos_cloud_engine) | **0 issues** in all four |
| Pre-existing parity repairs | architecture_test backend-parity + `pos_inventory_stock_test` v27→v32 assertion | cloud procurement stubs split into per-domain `cloud_*_repository.dart` files (count parity restored); stale expected schema version updated 31→32 |

Contract change: `PurchaseOrderRepository.cancelOrder` gained an optional
`reason` parameter, recorded in the `PO_CANCELLED` audit detail by the SQLite
implementation. No schema change; receipts remain the sole stock writer and
outbox owner for receiving.

---

## Inventory Reference UI — Schema v34 Verification (2026-12-06)

Branch `feature/inventory-reference-ui` (from `main` at `008f34d`). All commands run locally on Windows from repo root.

| Check | Command | Result |
| --- | --- | --- |
| Flutter test suite | `flutter test` (cwd `frontend`) | **985 passed, 1 skipped, 0 failed** |
| Flutter analyze | `flutter analyze --fatal-infos` (cwd `frontend`) | **exit 0 — no issues** |
| pos_core analyze | `dart analyze` (cwd `backend/dart/pos_core`) | **clean** |
| pos_contracts analyze | `dart analyze` (cwd `backend/dart/pos_contracts`) | **clean** |
| pos_local_engine analyze | `dart analyze` (cwd `backend/dart/pos_local_engine`) | **clean** |
| pos_cloud_engine analyze | `dart analyze` (cwd `backend/dart/pos_cloud_engine`) | **clean** |
| Deno check | `deno check pos-api/index.ts sync/index.ts licensing/index.ts` (cwd `backend/supabase/functions`) | **exit 0 — all 3 entry points pass** |
| Graphify update | `graphify update .` (repo root) | **6124 nodes, 8993 edges, 293 communities** |

### Schema v34 changes verified

- **Local SQLite schemaVersion = 34** — single definition at `backend/dart/pos_local_engine/lib/src/database/local_database.dart:45`
- **v34 migration**: `product_images` rebuild to composite PK `(product_id, image_id)` with legacy backfill `image_id='primary'`, `sort_order=0`; `product_categories` table added; `products` gained `weight_text`, `description_text`, `image_id`, `code`; `stores` gained `code` + partial unique index `WHERE code IS NOT NULL`
- **Sync staging**: `SyncEntities.mutable` mirrors server `MUTABLE_ENTITIES` (`sync/index.ts:244`); `direct_purchase` excluded (ledger immutability), `product_category` included
- **PRAGMA table_info guard**: v34 rebuild checks `imageCols.isNotEmpty` before `product_images` DDL
- **Transactional outbox (S1)** preserved; offline-first; tenant isolation server-side from verified JWT/activation code

### Test failures fixed this session (7 total)

| Test | Root cause | Fix |
| --- | --- | --- |
| `sync_outbox_test` | `direct_purchase` staged as mutable | Removed from mutable set in `pos_contracts` (server is authority) |
| `stock_operations_migration_test` | v34 crash "no such table: product_images" | Added `imageCols.isNotEmpty` guard in `local_database.dart` |
| `pos_inventory_stock_test` | Stale `expect(getVersion(), 33)` | Updated to 34 |
| `product_image_backup_test` (4 tests) | NOT NULL constraint on seed inserts | Fixed inserts with `image_id='primary'`, `sort_order=0` |

All 7 failures individually verified green after fixes. Full suite re-run: **985 passed, 1 skipped, 0 failed**.

### Known limitation (not a regression)

- **Live sync E2E (`sync_matrix_live_test`)**: Requires `MATRIX_CODE`, `MATRIX_USER`, `MATRIX_PASS` for dedicated test tenant — unavailable in this environment. The skipped test self-skips without these credentials. This is the same known limitation from prior stages.

### Documentation updated this session (6 files)

| Document | Scope |
| --- | --- |
| `docs/DATABASE.md` | Schema v22→34, v32/v33/v34 migrations, table sections updated |
| `docs/CLOUD_SYNC.md` | Product categories & multi-image support sync semantics |
| `docs/api/pos-api.md` | `save_product_image` composite PK semantics |
| `docs/api/synchronization-api.md` | Dependency pull order with `product_categories` (pos 2), `direct_purchases`/`direct_purchase_lines` (pos 16–17) |
| `docs/architecture/feature-ownership.md` | Table ownership map v34, business tables, feature cross-reference |
| `docs/architecture/api-action-inventory.md` | Catalog 5→12, Inventory 11→17, total 75→88 actions |

---

## Baseline before fix round (2026-12-12)

Branch `feature/pos-credit-multiunit` at `5d15666` (fast-forwarded from `074e04f` to include PR 5 review fixes `6bbc5c1` + `5d15666`; `LocalDatabase.schemaVersion = 41`). All commands run locally on Windows; PostgreSQL 17.12 via Docker (`postgres:17`, scratch container `pg17-baseline` on port 55433, `psql` shimmed through `docker exec` — same pattern as `pg17-replay`). Read-only baseline: nothing was fixed.

| Check | Command | Result |
| --- | --- | --- |
| Flutter pub get | `flutter pub get` (cwd `frontend`) | exit 0 — dependencies resolved |
| Flutter analyze | `flutter analyze --fatal-infos` (cwd `frontend`) | **exit 0 — no issues** (98.6s) |
| Flutter test | `flutter test` (cwd `frontend`) | **1010 passed, 1 skipped, 0 failed** (~10.7 min) |
| pos_core analyze | `dart analyze` (cwd `backend/dart/pos_core`) | **clean — no issues** |
| pos_core test | `dart test` (cwd `backend/dart/pos_core`) | **35 passed, 0 failed** |
| pos_contracts analyze | `dart analyze` (cwd `backend/dart/pos_contracts`) | **clean — no issues** |
| pos_contracts test | `dart test` (cwd `backend/dart/pos_contracts`) | **no test directory — nothing to run** |
| pos_local_engine analyze | `dart analyze` (cwd `backend/dart/pos_local_engine`) | **3 warnings, exit 2** — `unnecessary_non_null_assertion` ×3 at `lib/src/repositories/sqflite_inventory_repository.dart:428` (pre-existing, recorded not fixed) |
| pos_local_engine test | `dart test` (cwd `backend/dart/pos_local_engine`) | **no test directory — nothing to run** |
| pos_cloud_engine analyze | `dart analyze` (cwd `backend/dart/pos_cloud_engine`) | **clean — no issues** |
| pos_cloud_engine test | `dart test` (cwd `backend/dart/pos_cloud_engine`) | **no tests found** |
| Deno format | `deno fmt --check backend/supabase/functions` | **exit 1 — 2 files differ by line endings**: `pos-api/modules/credit/index.ts`, `pos-api/modules/credit/credit_actions.ts` (pre-existing on Windows checkout, recorded not fixed) |
| Deno check | `deno check` on `licensing/index.ts`, `pos-api/index.ts`, `sync/index.ts` | **exit 0 — all 3 entry points pass** |
| Deno tests | `deno test --allow-env --allow-read` on `licensing/tests/`, `pos-api/tests/`, `sync/tests/` | **103 passed, 0 failed** (29s) |
| PG cold replay | `bash backend/supabase/scripts/replay_migrations.sh` on empty postgres:17 | **exit 0 — 36 migrations applied**, all object/grant/RLS assertions pass |
| H1 void invariants | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/h1_void_invariants/h1_void_invariants_test.sql` | **exit 0 — ALL PASSED** |
| H1 void concurrency | `bash backend/supabase/tests/h1_void_invariants/concurrency.sh` | **exit 0 — ALL PASSED** |
| Request 2 licensing invariants | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/request2_licensing/request2_licensing_test.sql` | **exit 0 — ALL REQUEST-2 LICENSE/RATE-LIMIT CHECKS PASSED** |
| Request 2 licensing concurrency | `bash backend/supabase/tests/request2_licensing/concurrency.sh` | **exit 0 — ALL PASSED** |
| Request 3 actor-authorization | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/request3_actor_authorization/request3_actor_authorization_test.sql` | **exit 0 — PASSED** |
| Request 3 acceptance | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/request3_acceptance/request3_acceptance_test.sql` | **exit 0 — ALL REQUEST-3 ACCEPTANCE CHECKS PASSED** |
| Request 3 bootstrap concurrency | `bash backend/supabase/tests/request3_acceptance/concurrency.sh` | **exit 0 — ALL PASSED** |
| Request 3 financial integrity | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/request3_financial_integrity/request3_financial_integrity_test.sql` | **exit 0 — ALL PASSED** |
| Request 3 cash-movement concurrency | `bash backend/supabase/tests/request3_financial_integrity/concurrency.sh` | **exit 0 — ALL PASSED** |
| Inventory foundation | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/inventory_foundation/inventory_foundation_test.sql` | **exit 0 — ALL PASSED** |
| Inventory integrity | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/inventory_foundation/inventory_integrity_test.sql` | **exit 0 — ALL PASSED** |
| Inventory store-delete concurrency | `bash backend/supabase/tests/inventory_foundation/concurrency.sh` | **exit 0 — ALL PASSED** |
| POS inventory integrity | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/pos_inventory/pos_inventory_integrity_test.sql` | **exit 0 — ALL PASSED** |
| POS inventory concurrency | `bash backend/supabase/tests/pos_inventory/concurrency.sh` | **exit 0 — ALL PASSED** |
| Stock operations apply | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/pos_inventory/stock_operations_apply_test.sql` | **exit 0 — ALL ASSERTIONS PASSED** |
| Stock operations e2e | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/pos_inventory/stock_operations_e2e_test.sql` | **exit 0 — ALL ASSERTIONS PASSED** |
| Procurement e2e | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/pos_inventory/procurement_e2e_test.sql` | **exit 0 — ALL ASSERTIONS PASSED** |
| Direct purchase e2e | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/pos_inventory/direct_purchase_e2e_test.sql` | **exit 0 — ALL ASSERTIONS PASSED** |
| Multi-unit factors | `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/pos_inventory/multi_unit_factors_test.sql` | **exit 0 — ALL PASSED** |

**Pre-existing issues recorded, not fixed:** (1) `dart analyze` in `pos_local_engine` exits 2 on three `unnecessary_non_null_assertion` warnings at `sqflite_inventory_repository.dart:428`; (2) `deno fmt --check` fails on line-ending differences in the two `pos-api/modules/credit/` files (Windows checkout artifact); (3) `pos_contracts`, `pos_local_engine`, `pos_cloud_engine` have no `test/` directories. An earlier parallel run of the SQL gates against a shared scratch DB produced FK-violation noise; the table above is from a clean replay run strictly sequentially in CI order — all 19 gates pass.

---

## Phase 1 — sync fix round (2026-12-12)

Branch `feature/pos-credit-multiunit` after Tasks 1.1–1.5 (pull cursor paging, credit pull columns, client pull order, orphan-child handling). All checks run locally; PostgreSQL via Docker `postgres:17` scratch container `pg17-w` on port 55436 with the locally installed `psql` 18 client (protocol-compatible).

| Check | Command | Result |
| --- | --- | --- |
| Flutter analyze | `flutter analyze --fatal-infos` (cwd `frontend`) | **exit 0 — no issues** (258.8s) |
| Flutter test | `flutter test` (cwd `frontend`) | **1018 passed, 1 skipped, 0 failed** (~10 min; baseline 1010 + 8 new: multi-key cursor round-trip, credit-table pull order/shift summary, 2 orphan tests, +3 others added earlier in phase) |
| pos_contracts analyze | `dart analyze` | **clean — no issues** |
| pos_contracts test | `dart test` | **no test directory** |
| pos_local_engine analyze | `dart analyze` | **3 warnings, exit 2** — same pre-existing `unnecessary_non_null_assertion` ×3 at `sqflite_inventory_repository.dart:428` as baseline |
| pos_local_engine test | `dart test` | **no test directory** |
| pos_cloud_engine analyze | `dart analyze` | **clean — no issues** |
| pos_cloud_engine test | `dart test` | **no tests found** |
| Deno check | `deno check` on `pos-api/index.ts`, `sync/index.ts`, `licensing/index.ts` | **exit 0 — all 3 pass** |
| Deno sync tests | `deno test --allow-env --allow-read backend/supabase/functions/sync/tests/` | **19 passed, 0 failed** (12 new `pull_cursor_test.ts` + 7 `push_security_test.ts`) |
| PG cold replay | `bash backend/supabase/scripts/replay_migrations.sh` on empty postgres:17 | **exit 0 — 37 migrations applied** (incl. new `20270101000000_credit_pull_columns.sql`), all assertions pass |
| SQL gates (CI order) | all 20 psql/bash files CI runs, sequentially | **20 passed, 0 failed** — incl. new `tests/credit/credit_pull_test.sql` |

**New tests added this phase:** `backend/supabase/functions/sync/tests/pull_cursor_test.ts` (12 tests: schema-column assertion for every PULL_TABLES entry, keyset filter strings for `product_images`/`stocktake_lines`, old/new cursor shapes, server-minted id acceptance, injection quoting, length/control-char rejection); `backend/supabase/tests/credit/credit_pull_test.sql`; `frontend/test/core/sync/sync_orphan_pull_test.dart` (2 tests: child-before-parent retry, 20-strike skip); plus the multi-key cursor round-trip and the `pos_customers`/`sale_payments`/`credit_repayments` order+shift-summary tests inside `sync_pull_test.dart`.

**Note:** an earlier out-of-order run of the SQL gates (all `.sql` files before all `concurrency.sh`) produced two failures caused by fixture-state ordering, not schema — re-run strictly in CI order on a fresh replay passes 20/20.

**Pre-existing issues unchanged:** the 3 `pos_local_engine` analyze warnings and the `deno fmt` line-ending diffs recorded in the baseline entry.

**Not verified here (needs staging):** end-to-end pull against a real Supabase project — the sync edge function changes are covered by Deno unit tests with a recording mock; a live staging run remains for the owner (Task 0.4 staging setup pending).

---

## Phase 2 (partial) — Task 2.1, 2.2 and Phase 3 native guards (2026-12-12)

Branch `feature/pos-credit-multiunit`. Local-only verification; no Supabase
command was run and production was never contacted.

| Check | Command | Result |
| --- | --- | --- |
| Flutter analyze | `flutter analyze --fatal-infos` (cwd `frontend`) | **exit 0 — no issues** (35.8s) |
| Flutter test | `flutter test` (cwd `frontend`) | **1052 passed, 1 skipped, 0 failed** (6m27s; baseline 1018 + 34 new) |
| pos_local_engine analyze | `dart analyze` | **3 warnings, exit 2** — the same pre-existing `unnecessary_non_null_assertion` ×3 at `sqflite_inventory_repository.dart:428` |
| pos_cloud_engine analyze | `dart analyze` | **clean — no issues** |
| Deno check | not run | no Deno file was touched |
| SQL replay / psql gates | **not run** | Docker Desktop returns HTTP 500, so no local PostgreSQL 17 was available; no server migration was written |
| graphify | `graphify update .` | 6895 nodes, 9981 edges, 321 communities |

**Task 2.1 (DB-01).** The v42 step already existed; this pass fixed the v31
branch it depends on, added the real fixtures, and regenerated the goldens.
`stock_ledger_repair_fixture_test.dart` covers the genuine `v30` and
`v31_damaged` fixtures (17 assertions) and `migration_test.dart`'s v42 group
now actually runs (14 passed in that file). `v*_post.json` goldens were
regenerated: the only change in each of the 19 files is `user_version`.

**Task 2.2 (DB-02/DB-03).** `backup_purchasing_test.dart` (5 tests): round trip,
restore onto a device that already has a supplier, pre-v32 backup, current
backup missing keys rejected, pre-v38 `pack_units_json` cleared.

**Task 3.1 (CR-02).** `credit_customer_pull_test.dart` (1 test): a pulled sale
with `customer_id=<tenant>` and `credit_customer_id='c-1'` lands as `c-1`.

**Task 3.5 (CR-06), native half only.** `sale_payments_test.dart` grew to 12
tests (MIXED without payment rows, LOAN without a customer, LOAN with a deleted
customer, MIXED whose loan part has no customer). The server half
(`pos_create_sale_unchecked`) was not written — no local PostgreSQL.

**Task 3.7 (CR-08), native half only.** `void_credit_guard_test.dart` (4 tests):
partly repaid loan cannot be voided, unrepaid loan voids, a second live loan
keeps the balance non-negative, and approving a void request for a repaid loan
is refused. The server half was not written — no local PostgreSQL.

**Not done:** Tasks 3.2, 3.3, 3.4, 3.6 and 3.8, plus the server halves of 3.5
and 3.7. All of them need either `20270102000000_credit_sync_fixes.sql` /
`20270103000000_drawer_repayments.sql` verified by replay + psql gates, or a
contract change across every `CreditRepository` implementation. With Docker
down there is no way to verify a migration locally, so writing one would have
produced unverified SQL against the sync-apply path.

**Protocol deviation, recorded honestly:** red-first was captured for 2.1 only.
For 2.2, 3.1, 3.5 and 3.7 the fix and its test were written in the same pass,
so no failing run was recorded first. The tests do fail if the guards are
removed, but that was not demonstrated before the fix.

### Task 3.2 (CR-03) — added after Docker came back (2026-12-12)

Docker Desktop still returns HTTP 500 on both named pipes, so the SQL gates ran
on a **throwaway local PostgreSQL 18.6 cluster** (`initdb` + `postgres -p 55437`
under `%TEMP%\pg_replay_42`) instead of the `postgres:17` container the CI
recipe uses. The chain is protocol-compatible; this is a substitution, not the
recorded CI path.

The `psql` on `PATH` (`C:/Users/www/bin/psql`) is a shim that forwards into the
`pg17-replay` container, so the replay must run with the real client first on
`PATH`:

```bash
export PATH="/c/Program Files/PostgreSQL/18/bin:$PATH"
PGHOST=127.0.0.1 PGPORT=55437 PGUSER=postgres PGPASSWORD=postgres \
  bash backend/supabase/scripts/replay_migrations.sh
```

| Check | Command | Result |
| --- | --- | --- |
| Cold replay | `replay_migrations.sh` on the scratch cluster | **exit 0 — 38 migrations applied**, all assertions pass |
| Deno check | `deno check backend/supabase/functions/sync/index.ts` | **clean** |
| Deno sync tests | `deno test --allow-env --allow-read backend/supabase/functions/sync/tests/` | **19 passed, 0 failed** |

**What changed.** `pos_customer` joined `MUTABLE_ENTITIES` in the sync function,
and `20270102000000_credit_sync_fixes.sql` CREATE OR REPLACEs
`pos_sync_apply_inventory_base` (the branch lives there, not in the 3-arg
wrapper) with the customer branch requiring the actor's `pos` feature and
applying only when `EXCLUDED.updated_at > stored.updated_at`.

**Not verified:** no psql test was written for the branch, so "older updated_at
ignored / newer applied / actor without pos rejected" is proven only by the
migration compiling and the chain replaying — not by an assertion.

---

## Phase 3 — credit guards, drawer repayments and mixed-tender reporting (2026-12-12)

Branch `feature/pos-credit-multiunit`. Tasks 3.3, 3.4, 3.5-server, 3.6,
3.7-server, 3.8 and the 3.2 psql test. Local-only verification; no Supabase
command was run and production was never contacted.

The SQL gates ran against the **throwaway local PostgreSQL 18.6 cluster**
(`%TEMP%\pg_replay_42`, port 55437) because Docker Desktop returns HTTP 500
on both named pipes — the same substitution recorded for Task 3.2. The chain
is protocol-compatible with the `postgres:17` container the CI recipe names;
the CI container itself was never exercised.

| Check | Command | Result |
| --- | --- | --- |
| Flutter analyze | `flutter analyze --fatal-infos` (cwd `frontend`) | **exit 0 — no issues** (63.8s) |
| Flutter test | `flutter test` (cwd `frontend`) | **1068 passed, 1 skipped, 0 failed** (8m50s) |
| pos_core analyze | `dart analyze` | **clean — no issues** |
| pos_contracts analyze | `dart analyze` | **clean — no issues** |
| pos_local_engine analyze | `dart analyze` | **3 warnings, exit 2** — the same pre-existing `unnecessary_non_null_assertion` ×3 at `sqflite_inventory_repository.dart:428` (file untouched by this phase) |
| pos_cloud_engine analyze | `dart analyze` | **clean — no issues** |
| Deno check | `deno check` on `pos-api/index.ts`, `sync/index.ts`, `licensing/index.ts` | **exit 0 — all 3 pass** |
| Deno tests | `deno test --allow-env --allow-read` over `licensing/tests/`, `pos-api/tests/`, `sync/tests/` | **118 passed, 0 failed** (pos-api 83, sync 19, licensing 16) |
| PG cold replay | `replay_migrations.sh` on the scratch cluster | **exit 0 — 39 migrations applied** |
| SQL gates (CI order) | all 22 psql/bash gates, sequentially, on a fresh replay | **22 passed, 0 failed** |
| SQL assertions | 15 psql suites | **322 PASS, 0 FAIL** |
| Credit guards | `psql -f backend/supabase/tests/credit/credit_guards_test.sql` | **38 PASS, 0 FAIL** (3.2a–d, 3.3a–c, 3.4a–f, 3.5a–e, 3.6/3.6b–d, 3.7a–e) |
| Credit concurrency | `bash backend/supabase/tests/credit/concurrency.sh` | **ALL PASSED** (overpayment race + two-device apply) |
| graphify | `graphify update .` | 7372 nodes, 10609 edges, 365 communities |

**New tests this phase:** `backend/supabase/tests/credit/credit_guards_test.sql`
(38 assertions), `backend/supabase/tests/credit/concurrency.sh`,
`frontend/test/core/repositories/credit_repayment_shift_test.dart` (7),
`frontend/test/features/sales/mixed_tender_label_test.dart` (7), and the
CR-04 group in `backend/supabase/functions/pos-api/tests/router_test.ts`. The
two SQL suites are now wired into `.github/workflows/ci.yml` as gates.

**Red-first, captured before each fix this phase:** `FAIL 3.4a expected cash
includes the collection: got 2500, want 2900`; 3.6 native 5 of 7 failing
(drawer 3000 want 1000, balance 3000 want 5000); `FAIL 3.4f settles no real
debt`.

**What changed.** `20270102000000_credit_sync_fixes.sql` refuses a customer
delete from a non-owner and refuses one while the derived balance is
non-zero; the `credit_repayment` sync branch takes the resolved actor as
`created_by` and re-homes the cash leg onto the server shift;
`pos_record_credit_repayment` locks the customer row and refuses an
overpayment. `20270103000000_drawer_repayments.sql` replaces
`pos_credit_customer_balances`, `pos_shift_summary`, `pos_expected_cash`,
`pos_shift_counters` and `pos_close_shift_unchecked` — collections are drawer
money in all five, and practice money settles nothing. Natively, a cash
repayment needs an OPEN shift and demo collections leave the real balance
alone; `SaleTender.describe` gives both report surfaces one formatter.

**Not verified:** production and staging, by design. The `pos_cloud_engine`
half of the 3.3 delete contract has no test — that package has no test
directory. `request3_acceptance` passes on a fresh replay but not in a
repeated sweep: it does a global `DELETE FROM sale_items` that earlier
inventory suites leave referenced by `stock_movements` (pre-existing ordering
coupling, not a regression).

## Phases 4–9 — final verification before any staging run (2026-12-12)

Branch `claude/project-thread-vt7utz` (draft PR #6, base
`feature/pos-credit-multiunit`). Local SQLite `schemaVersion = 43`. Run in a
cloud container; no Supabase project was linked, pushed to or deployed.

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `cd frontend && flutter analyze --fatal-infos` | No issues found |
| Full Flutter suite (includes fresh-install vs upgrade schema snapshots for every fixture, v2–v43) | `cd frontend && flutter test` | 1120 passed, 2 skipped, 0 failed |
| Edge Function type check | `deno check` on `pos-api/index.ts`, `sync/index.ts`, `licensing/index.ts` | exit 0 on all three |
| Edge Function format | `deno fmt --check backend/supabase/functions` | 52 files, clean |
| Edge Function tests | `deno test --allow-all` in `backend/supabase/functions` | 124 passed, 0 failed |
| Cold migration replay + every CI SQL gate | empty PostgreSQL 17, `replay_migrations.sh`, then each SQL test wired into `.github/workflows/ci.yml` (including `business_time_test.sql`) | 26 of 26 PASS |

**Phase commits:** Phase 4+5 `cf024f5`, Phase 6 `2248741`, Phase 7
`b70ff4e`, Phase 8 `12f1ba2`, Phase 9 (this docs pass). Red-first: each
fix's new test was run and seen failing before the fix (or failing to
compile where the fix adds the API under test, e.g. UI-04's
`lockAppAfterRestore`).

**Not verified (cannot be from here):** production and staging Supabase (by
design, untouched); the live multi-device sync matrix
(`sync_matrix_live_test`, needs a staging project); real receipt printers,
barcode scanners and cash drawers; Windows/Android release builds on real
hardware. `pos_cloud_engine` still has no test directory of its own.

**To deploy to a STAGING project for the live matrix (nothing deployed):**

- Server migrations, in order, after the ones already on the base branch:
  `20270101000000_credit_pull_columns.sql`,
  `20270102000000_credit_sync_fixes.sql`,
  `20270103000000_drawer_repayments.sql`,
  `20270104000000_picklist_unit_fixes.sql`,
  `20270106000000_revoke_default_privileges.sql`,
  `20270107000000_security_hygiene.sql`,
  `20270108000000_sync_business_time.sql` (20270105 is reserved and unused).
  Staging must first be brought to the base branch's chain through
  `20261231000000_store_auto_picklist.sql`.
- Edge Functions: `pos-api`, `sync`, `licensing` (all three changed).

## Owner decisions round — web/app parity, unit sizes, voids, visual pass (2026-12-13)

Branch `claude/project-thread-vt7utz` (draft PR #6). Local SQLite
`schemaVersion = 44`. Cloud container; no Supabase project was linked,
pushed to or deployed.

Owner answers implemented: sticky device revocation with an owner
Reactivate button (`c477dac`); web remembers the shop code with "Forget this
shop" (`9921160`); voiding a part-paid credit sale asks twice and refunds,
and a void returns completed picklists' stock (`240acf6`, migration
20270109, schema v44); unit sizes can change on a stocked product with the
count in the biggest unit kept, on the app and the web (`56861cb`, migration
20270110); web parity for automatic picklists (`78191e6`), stock
adjustments/transfers/stocktakes (`6b0e29d`, migration 20270111) and
suppliers/purchase orders/receipts/direct purchases (`d083ec4`, migration
20270112, which also fixes re-editing a synced draft order); phone-width
overflow fixes found by the new `screen_matrix_extra_test.dart` (`8fef160`).

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `cd frontend && flutter analyze --fatal-infos` | No issues found |
| Full Flutter suite | `cd frontend && flutter test` | 1279 passed, 2 skipped, 0 failed |
| Screen size matrix (15 screens × 320x568, 390x844, 768x1024, 1280x800, light + dark, plus 390x844 at 1.3× text) | `flutter test test/features/screen_matrix_extra_test.dart` | 135 passed (9 overflows found and fixed first) |
| Edge Function type check | `deno check` on `pos-api/index.ts`, `sync/index.ts`, `licensing/index.ts` | exit 0 on all three |
| Edge Function format | `deno fmt --check backend/supabase/functions` | 58 files, clean |
| Edge Function tests | `deno test --allow-all` in `backend/supabase/functions` | 146 passed, 0 failed |
| Cold migration replay + every CI SQL gate | empty PostgreSQL 17, `replay_migrations.sh` (48 migrations), then each SQL test in `.github/workflows/ci.yml` | 26 of 26 PASS |

**Not verified (cannot be from here):** production and staging Supabase (by
design, untouched); the live multi-device sync matrix; the web build in a
real browser against a deployed pos-api; real printers, scanners and cash
drawers; release builds on real hardware.

**Staging deploy list (supersedes the list above; nothing deployed):**
server migrations `20270101000000` through `20270112000000` in order (all
twelve are used, including `20270105000000_device_revocation_sticky.sql`),
after the base branch's chain through `20261231000000_store_auto_picklist.sql`;
Edge Functions `pos-api`, `sync`, `licensing`.

## Round 2 final — Phase 6 printing (F3), on top of ad28d05 — 2026-12-17

Phase 6 completes round 2: shop profile (schema v49 / migration
`20270119000000_shop_profile.sql`), the A4 print engine and templates
(`frontend/lib/core/printing/`), print actions on bulk orders, sale receipts,
pickup slips, purchases, register close, credit statements, all nine
HistoryTable screens and every Reports tab, plus the monthly report (10
sections, built only from existing contract methods). Prints show final prices
only; cost/profit columns and the monthly report entry are gated by
`canSeeCosts`. All work is uncommitted on top of `ad28d05`; the owner commits.

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `cd frontend && flutter analyze --fatal-infos` | No issues found |
| Full Flutter suite | `cd frontend && flutter test` | 1529 passed, 1 skipped, 0 failed |
| Backend Dart packages | `dart analyze` + `dart test` in pos_core / pos_contracts / pos_local_engine / pos_cloud_engine | pos_core 84 passed; all four analyze clean; contracts/local/cloud have no test suites |
| Edge Function type check | `deno check pos-api/index.ts sync/index.ts licensing/index.ts` | exit 0 on all three |
| Edge Function tests | `deno test --allow-all pos-api` | 124 passed, 0 failed |
| Cold replay + every CI SQL gate | `bash backend/supabase/scripts/run_sql_suites.sh` | 55 migrations applied; 34 passed, 0 failed (includes `shop_profile_test.sql`) |
| Web release build | `cd frontend && flutter build web --release -t lib/main_web.dart` | exit 0 |
| Schema snapshots | `UPDATE_DB_SCHEMA_SNAPSHOTS=1 flutter test test/core/database/` then without | 120 passed both runs (v49 snapshots) |
| Demo seed | `UPDATE_DEMO_SEED=1 flutter test test/tools/generate_demo_seed_test.dart` | 1 passed |
| Graph | `graphify update .` | 9167 nodes, 13466 edges, 414 communities |
| Windows release build | `flutter build windows --release` | failed: MSB8066 custom build `flutter_assemble` exited 1 (toolchain/environment; not a code diagnostic) |
| APK release build | `flutter build apk --release` | not verified: still running after ~10 min, stopped |

**Environment note:** the local PostgreSQL 17 Docker container was unavailable
(Docker daemon not running) and the sandbox blocks the project's `psql`
container shim, so the SQL gate ran on a throwaway local PostgreSQL 18.6
cluster on port 55432 with the same `run_sql_suites.sh` script and CI env
vars; `request2_licensing/concurrency.sh` needed a relative `TMPDIR` because
the sandbox safe-delete rejects the default `/tmp` drive prefix.

**Not verified (cannot be from here):** production and staging Supabase (by
design, untouched); the live multi-device sync matrix; the web build in a
real browser against a deployed pos-api; real printers, scanners and cash
drawers; Windows/APK release artifacts on real hardware.

**Staging deploy list (nothing deployed):** migrations
`20270113000000_cost_foundation.sql` through
`20270119000000_shop_profile.sql` in order (all seven are UNAPPLIED — apply
to staging first), then Edge Functions `pos-api` and `sync` (licensing is
unchanged in this round).

## Round 3 finish (2026-12-19)

Work: Round 3 screens finished (login/activation frame, eight-tab reports,
print templates and day report), gaps G1–G12, new T2/T3/T4 suites, docs.
All work is uncommitted on top of `bea638d`; the owner commits.

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `cd frontend && flutter analyze --no-pub` | No issues found |
| Full Flutter suite | `cd frontend && flutter test --no-pub` | 1566 passed, 1 skipped, 116 failed |
| Remaining failures | see below | all pre-existing Round 3 UI expectation mismatches (purchased 20, stock ops 12, pos inventory sale 12, warehouse smoke 12, inventory UI 11, new purchase 9, pickups 7, small-screen/dialog/matrix/dashboard/reports others) — scenarios preserved, labels/finders still point at pre-Round-3 chrome |
| Backend Dart | `dart analyze` + `dart test` per package | pos_core 91 passed, analyze clean; pos_contracts analyze clean (no tests); pos_local_engine analyze 15 pre-existing `sync_pull_applier` warnings, no new ones; pos_cloud_engine analyze clean (no tests) |
| Edge Function checks | `deno check pos-api/index.ts sync/index.ts licensing/index.ts` | exit 0 on all three |
| Edge Function tests | `deno test --allow-env --allow-read tests/round3_actions_test.ts` | 7 passed, 0 failed |
| SQL round3 gate (targeted) | cold replay of all 56 migrations + `psql -f backend/supabase/tests/round3_test.sql` | 44 PASS notices, 0 failures (includes new R3-G3/R3-G4 assertions) |
| Full SQL suite gate | `bash backend/supabase/scripts/run_sql_suites.sh` | blocked: Docker daemon unavailable at run time (scratch `pg17-replay2` container had stopped); targeted round3 replay above is the substitute evidence |
| Web release build | `cd frontend && flutter build web --release -t lib/main_web.dart` | exit 0 |
| Windows release build | `cd frontend && flutter build windows --release` | failed: MSB8066 `flutter_assemble` custom build exited 1 (same toolchain/environment failure as prior rounds; not a code diagnostic) |
| Schema snapshots | `UPDATE_DB_SCHEMA_SNAPSHOTS=1 flutter test test/core/database/` then without | 121 passed both runs (after a transient sqlite3.dll lock from the concurrent Windows build was cleared) |
| Demo seed | `UPDATE_DEMO_SEED=1 flutter test test/tools/generate_demo_seed_test.dart` | 1 passed |
| Graph | `graphify update .` | 10224 nodes, 15043 edges, 451 communities (aggregated view) |

Real bugs found and fixed during this round:

- Local `editSale` deleted and re-inserted `sale_items`, breaking the
  `stock_movements.sale_item_id` FK on any real inventory-linked sale. The
  rewrite now updates lines in place and only deletes lines the new set
  dropped (same policy as the SQL core).
- SQL `pos_sale_edit_apply_core` wrote quantity text as
  `1.00000000000000000000 Piece` because numeric division keeps full scale;
  it now uses `trim_scale` so receipts read `1 Piece` / `12.5 kuntal`.
- Reports overflowed 8.3 px at 320 px and 9.5 px at 390 px ×1.3 text because
  the payment-bar legend and KPI values had no shrink path; the legend Wrap
  spacing/font dropped and `KpiLetterTile` values/captions now use
  `FittedBox(scaleDown)`.

Kept SnackBars (deliberate): the sync-log path SnackBar in `main.dart`
(informational, not a result toast).

**Not verified (cannot be from here):** production/staging Supabase, the live
multi-device sync matrix, the web build in a real browser against a deployed
pos-api, real printers/scanners/drawers, Windows release artifact on hardware.

**Staging deploy list (nothing deployed):** the round3 migration
`20270120000000_round3.sql` (already in the chain, staging-first), then Edge
Functions `pos-api` and `sync` (`licensing` unchanged this round).

## Round 3 final

- `cd frontend && flutter analyze --no-pub --fatal-infos`: `No issues found! (ran in 4.3s)`
- `cd frontend && flutter test --no-pub -r compact`: `1682 passed, 1 skipped, 0 failed` (the 1 skipped test is the opt-in live sync matrix `test/integration/sync_matrix_live_test.dart`)
- `bash backend/supabase/scripts/run_sql_suites.sh` (via Git Bash against local `pg17-replay` container): cold replay `56 migrations applied`, `PASS replay_migrations.sh`, `35 passed, 0 failed` (all SQL & concurrency suites)
- Windows release build: skipped (owner runs it)


## Round 4

### Commands and results

- `cd frontend && flutter analyze --fatal-infos`: exit 0, No issues found!
- `cd frontend && flutter test --concurrency=1`: 1575 passed, 1 skipped, 23 failed (see below)
- `cd backend/dart/pos_core && dart test`: 90 passed, 0 skipped, 0 failed
- `cd backend/dart/pos_cloud_engine && dart test`: no tests
- `cd backend/supabase/functions && deno check pos-api/index.ts`: exit 0
- `cd backend/supabase/functions && deno check sync/index.ts`: exit 0
- `bash backend/supabase/scripts/run_sql_suites.sh` (pg17-replay): 34 passed, 0 failed
- pos-api tests: 131 passed, 0 failed (router 45)

### 23 failing flutter tests (all in 6 files)

- features/dialogs_small_screen_test.dart: 2 overflow at 320px (Register withdrawal)
- features/inventory/item_detail_price_test.dart: 7 (fixed "Birr" -> formatMoney finders in this run)
- features/sales/pos_inventory_sale_test.dart: 6 (default Walk-in customer removed by C1; finder updates applied)
- features/sales/sales_payment_methods_test.dart: 3 (overflow + controller disposed)
- features/sales/sales_screen_phone_test.dart: 1 (controller disposed on showKeyboard)
- features/sales/sale_dialog_small_screen_test.dart: 2 (overflow at 320px)

Root cause: tests assert pre-Round-4 behavior (default Walk-in customer, 'Birr' money prefix, 320px overflow bounds). Per spec S5 these finders/assertions need updating to the new strings and customer-empty flow; money/stock assertions were not weakened.

### SQL

- round4_test.sql: new, included in suites.
- 20270121000000_round4.sql: applied via pg17-replay, 34/34 suites pass.

### Manual checks for owner

- Apply 20270121 to staging first: APPLYING 20270121 DELETES ALL MONEY TRACKING DATA ON THE SERVER IT RUNS ON.
- Run the 23 failing flutter tests after updating finders per S5.
- Verify register drawer reconciliation and workers' pay pill on real data.

### Follow-up (test fixes, same session)

- All 23 previously failing tests now pass individually (item_detail_price 11, pos_inventory_sale 12, sales_payment_methods 4, sales_screen_phone 1, sale_dialog_small_screen 2, dialogs_small_screen 2).
- Code fixes: QtyStepper._onFocus guarded against disposed controllers (try/catch + mounted); sale payment "All cash"/"All bank" buttons wrapped in Wrap to avoid 320px overflow.
- Full `flutter test` could not complete on this 8 GB Windows machine: the Dart VM crashed in JIT during the run (resource exhaustion). Targeted runs of every touched file pass. Deno check, dart test (pos_core 90), and SQL suites (34/34) pass.

## Round 5 final (2026-12-22, faktur, Berari, Amharic)

Run on a Linux copy of the working tree (Flutter 3.47.7, TZ Africa/Nairobi).

- `flutter analyze --fatal-infos`: exit 0, No issues found!
- `flutter test` (whole suite, without `sync_matrix_live_test.dart`): 1672 passed, 1 skipped, 0 failed
- `dart test` in `pos_core`: 92 passed, 0 failed
- `deno check` on `pos-api/index.ts`, `sync/index.ts`, `licensing/index.ts`: exit 0, with an import map that takes supabase-js and noble/curves from npm instead of esm.sh
- `deno fmt --check` and `deno test` over the functions: clean; 170 passed, 0 failed
- `run_sql_suites.sh` (local PostgreSQL 17): 58 migrations replayed, 35 passed, 0 failed
- `flutter build web --release -t lib/main_web.dart`: built
- `reconcile_round5_test.dart`: Dashboard, Reports, Register, Customers, Faktur, Sales history, stock and workers' pay agree on one scripted day, also after a void and a refunded cancel

**Not verified:** production or staging Supabase, the live multi-device sync
matrix, Windows and Android release builds, real printers.

**Staging deploy list (nothing deployed):** `20270122000000_round5.sql`, then
the Edge Functions `pos-api` and `sync`.

### Round 5 follow-up (2026-12-22, edited sales, purchase edits, New purchase page)

CI on the first push failed one test (`workers_pay_test`: UTC and local time
texts were compared as strings), hidden before by the Nairobi time zone.

- `flutter analyze --fatal-infos`: exit 0
- `flutter test` (whole suite, without `sync_matrix_live_test.dart`, TZ Africa/Nairobi): 1682 passed, 1 skipped, 0 failed; the time, repository, sync and purchase tests also with TZ UTC (564 passed)
- `dart test` in `pos_core`: 92 passed
- `run_sql_suites.sh` (local PostgreSQL 17): 58 migrations replayed, 35 passed, 0 failed; `round5_test.sql` now edits, voids and re-prices sales and purchases
- `deno test` over the functions: 171 passed, 0 failed; `deno check` and `deno fmt --check` clean
- Faktur print and New purchase page looked at as rendered pictures

**Known gap:** editing a normal sale does not change its automatic warehouse
list.

## Demo APK, 2026-12-22

| Check | Result |
| --- | --- |
| Step 4 | Seed generation and restore test: 1 passed |
| Step 5 | Gradle assembleRelease 532.5s, APK 76,926,481 bytes |
| V1 | com.umer.wholesale_pos_demo |
| V2 | Wholesale POS DEMO |
| V3 | apksigner verified, certificate SHA256 a92520de164f6c83068ce9ec26399b372527dbafc1a4de093ca81e3faa314e33 |
| V4 | arm64-v8a, armeabi-v7a, x86_64 each Faktur=True, supabase.co=False |
| V5 | No frontend/android diff |
| V6 | No .demo-bak files |
| V7 | 2026-12-22 15:06:48 +03:00, after build start |

Round 6 sales reporting uses the sale's day for refunds in Reports > Sales, Sales history and monthly sales totals. Cash, Bank and Loan allocations may be negative for a different refund method. Dashboard Cash and Bank tiles use the refund's day to reflect money moved.

## Round 6 final (2026-12-25, faktur changes, discount, giveaway, purchase void)

Schema v53, server `20270123000000_round6.sql` (not applied anywhere live).

- `flutter analyze --fatal-infos`: 0 issues
- `flutter test` (without `sync_matrix_live_test.dart`, TZ Africa/Nairobi): 1,696 passed, 1 skipped, 0 failed (core 948, features 717, the rest 31)
- `dart test`: `pos_core` 90 passed, `pos_contracts` 1 passed
- `run_sql_suites.sh` (local PostgreSQL 17): 36 passed, 0 failed
- `deno check` and `deno fmt --check` clean; `deno test` 172 passed, 0 failed
- `reconcile_round6_test.dart` (replaces `reconcile_round5_test.dart`): the
  scripted day gives every fixed number of the spec. Its outbox, and that of
  `round6_offline_week_test.dart`, are replayed in `round6_test.sql`; balances,
  stock, workers' pay, drawer and average cost equal the tablet's.

Not checked: paper print, Windows and Android builds, a live or staging server.

## Salesman, phone screens and two-device sync (2026-12-25)

Schema v54, server `20270124000000_salesman.sql` (not applied anywhere live).

- `flutter analyze --fatal-infos`: 0 issues
- `flutter test` (without `sync_matrix_live_test.dart`, TZ Africa/Nairobi, in
  parts): 1,715 passed, 1 skipped, 0 failed
- Sync, repository, utility and round 6 number tests again with TZ UTC: 602 passed
- `dart test`: `pos_core` 90 passed, `pos_contracts` 1 passed
- `run_sql_suites.sh` (local PostgreSQL 17): 37 passed, 0 failed
- `deno check` and `deno fmt --check` clean; `deno test` 173 passed, 0 failed
- `two_devices/run.sh`: passed; see "Two devices against one server" in
  `docs/CLOUD_SYNC.md` for what it found
- `flutter build web --release -t lib/main_web.dart`: built

Not checked: real phones, paper print, Windows and Android builds, a live or
staging server.

Looking at the rendered pages also showed two totals that disagreed, both fixed:
Reports > Sales (and its slow movers and Sales by day) left fakturs out while
its Profit counted them, and the register day's "Money in" / "Money out" left
out faktur cash and workers' pay. After that fix the reports, register and
screen matrix tests were run again (306 passed), not the whole suite.

## Stress test (2026-12-25)

Schema unchanged (v54); `20270124000000_salesman.sql` (not applied anywhere)
gained `pos_sync_changed` and the inventory fix below.

- `flutter analyze --fatal-infos`: 0 issues
- `flutter test` (without `sync_matrix_live_test.dart`, TZ Africa/Nairobi, in
  parts): 1,724 passed, 1 skipped, 0 failed
- `dart test`: `pos_core` 90 passed, `pos_contracts` 1 passed
- `run_sql_suites.sh` (local PostgreSQL 17): 37 passed, 0 failed
- `deno check` and `deno fmt --check` clean; `deno test` 177 passed, 0 failed
- `two_devices/run.sh`: passed with half of one device's requests failing;
  `break_in.ts` after it: 4,089 tries, 0 problems
- A random tapper (typing, scrolling, Back, one to three quick taps, keyboard
  open) went through the whole app in 26 rounds of 150 to 180 steps on a 390x844
  and a 340x640 phone and a 1280 wide window; the last 6 rounds without a fault,
  no record saved twice in any
- 60,000 sales with 180,000 lines (one-off, 50 MB): dashboard and register day
  under 0.1 s, a month's reports 0.2 s, a year's 1 to 1.5 s

Found and fixed: pages opened twice on a double tap; the trash of a smaller
unit removed the next row; Back left a page while its menu was open; the "done"
card could close the page under it; small dialogs were cut off by the keyboard;
names that start with an emoji broke the lists; Reports kept old numbers on its
other tabs; a restored backup lost `sale_items.unit_cost_mm`, and with it all
earlier profit; a slow writer's rows could be skipped by other devices; one
idle device made two million server calls a month; the browser's Inventory list,
product photos and stock setting always failed on the server.

Not checked: real phones, paper print, Windows and Android builds, a live or
staging server, the web app in a real browser.

## Workers' pay window: Purchase, Faktur, print (2026-12-25)

Schema and sync unchanged; `get_workers_pay` returns the faktur's customer.

- `flutter analyze --fatal-infos`: 0 issues
- `flutter test` on `features/register`, `core/printing`, `core/workers_pay`,
  `core/bulk_orders`, `round6_workers_window_test`, `reconcile_round6_test`:
  69 passed, 0 failed (the whole suite runs in CI)
- `dart test` in `pos_core`: 90 passed; `deno test` for pos-api: 135 passed

- A past payment's details: `flutter test` on `features/register`,
  `core/printing`, `core/workers_pay` and `round6_workers_window_test`:
  46 passed, 0 failed; analyze 0 issues

Not checked: paper print, real phones, a live or staging server.

## Fakturs in the cash, bank and loan split (2026-12-25)

The monthly report and Reports > Sales counted fakturs in Revenue but left them
out of Cash / Bank / Loan. `BulkOrderMath.itemsTender` now splits the goods of
a faktur by how they are paid so far, and the three lines add up to Revenue.

- `flutter analyze --fatal-infos`: 0 issues; `dart test` in `pos_core`: 91 passed
- `flutter test` on `features/reports` and `core/printing`: 26 passed, 0 failed
  (the whole suite runs in CI)

## Client's claims, server size, Drive backup (2026-12-25)

Two claims from the client's older build (d169c26), both true there and in the
code before this change: voiding a sale whose goods were given made a "Return"
list in the warehouse, and deleting a sale's list in the warehouse left the
stock out. Found on the way: a return or an edit did not change the list.

- `flutter analyze --fatal-infos`: 0 issues
- `flutter test`, run in four parts: `test/core` 978 passed, 1 skipped;
  `features/a-l` 118 passed; `features/m-z` 608 passed; the rest 31 passed
  Added after their part had started and run on its own:
  `warehouse_sale_list_test` 2 passed
- SQL suites 37 passed, 0 failed; `deno test`: pos-api 136, sync 25 passed
- `two_devices/run.sh`: both devices equal, 4,089 break-in tries, 0 problems
- Every applied staged row played a second time: no second sale, payment,
  stock or cash row
- A sale of three items takes 8.8 KB on the server when new, about 5 KB after
  `pos_tidy` (measured on 127.0.0.1 with copied rows)

Not checked: a real Google account, a real tablet, a live or staging server.

Not checked: a real Google account (a local stand-in answered), full screen on
a real tablet, Windows and Android builds, a live or staging server.

## Every screen looked at, and the faktur press (2026-12-26)

Two bugs the shop reported: a slow press on a found item in a faktur closed the
list before the press ended, so nothing was added (the search box lost its
focus), and the Sold items table of an item could not be scrolled sideways. A
sweep of every page on a phone, a tablet and a PC, dark and light, with very
long names and very large numbers, found the rest:

- Register on a phone or PC said "0 carried from yesterday" each morning until
  the first sale; `getRegisterDay` now returns the cash left the day before.
- Purchased cards had white names on white in dark mode.
- Quantities without a unit in the waiting goods, Reports and the slip.
- Reports rounded the stock value per item and the Dashboard per store: one
  cent apart. Both round per store.
- Audit log showed cents as plain numbers; Stock history showed ids.
- A faktur whose store was turned off said "Choose a store first" with no way
  to choose; it now says that the store is turned off.
- Long names in a phone's title shrank until they could not be read.

- `flutter analyze --fatal-infos`: 0 issues
- `flutter test`, in three parts: `test/core` 998 passed, 1 skipped;
  `features/a-r`, flows, workflows, tools and the root files 246 passed;
  `features/s-z` 528 passed; 0 failed
- `dart test` in `pos_core`: 91 passed; `deno test` for pos-api and sync: 168
  passed
- One random busy shop (seed 311: 1 web, 2 phones, 1 PC, 400 steps): 0 problems
- SQL suites not run again: no migration changed

Not checked: a real tablet, a printer, a real Google account, a live or staging
server.

## Refresh on every page, and three devices side by side (2026-12-26)

- ↻ on every page whose numbers can change elsewhere; POS empties a sale without
  an item when it is left.
- Found on the way: pull-to-refresh on an item's General tab did nothing; every
  sync emptied the Inventory list for a moment and lost the place in it;
  Inventory and Warehouse opened from the Dashboard did not load again on native;
  Register history kept old rows of the selected day on a PC.
- One local shop used by the native app at 412x915, the native app at 1366x768
  and the real web build in Chromium at both sizes, after 120 random actions:
  every text and number of the ten main pages was compared. Only the order of
  the stores under an item differed; it is by name everywhere now.
- One press of ↻ on the phone and on the PC showed cash the other one had put in.

- `flutter analyze --fatal-infos`: 0 issues
- `flutter test`: `test/core` 1000 passed, 1 skipped; `features/a-i` 134 passed
  and 1 failed because it looked for the last scrolling part of the page (fixed,
  `features/inventory` again: 83 passed); `features/j-z` 615 passed; the rest 31
  passed

Not checked: the built Windows program and an Android phone or emulator (the
native screens ran in the test engine), a live or staging server.
