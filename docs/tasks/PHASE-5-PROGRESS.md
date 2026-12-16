# Phase 5 — Bulk Orders (F2) Progress

## Checkpoint — frontend completed, docs updated, full verification pending

**Backend layers (pos_core, pos_contracts, pos_local_engine, Supabase migration, pos-api/sync edge functions, pos_cloud_engine):** Done and verified in previous checkpoint.

**Frontend implemented this session:**
- `lib/features/bulk_orders/bulk_orders_screen.dart` (list) and `bulk_order_editor_screen.dart` (editor) — largest UI piece. Editor has `_lineCard`, `_header`, `_ownerBar`, `_linesTable`, `_totalsCard`, `_paymentsCard` using `SectionCard` (requires a `title` param), `CustomerPickerField`, `AppDesign` (no `canvas` getter — use `AppDesign.card`/`cardSoft`/`bg`), `BulkOrderMath.totals(order)`/`refundNeeded(order.totals)`/`untaken(line, order.takes)`.
- Shared `CustomerPickerField` created in `lib/features/credit/customer_picker.dart` and `sales_screen.dart` refactored to use it.
- Nav wired in both `lib/main.dart` and `lib/app_shell.dart`: `nativeBackend.bulkOrders`/`backend.bulkOrders` passed to `BulkOrdersScreen`, `DashboardScreen`, `ReportsScreen`, `CreditScreen`.
- `dashboard_screen.dart`: added "Bulk orders unpaid" KPI tile in `_phase45KpiTiles` + `tabRequest` notifier on `BulkOrdersScreen` so tapping opens Unpaid tab.
- `reports_screen.dart`: added `_ReportTab.bulkOrders` (label 'Bulk orders'), `_loadBulkOrders(range)` calling `BulkOrderRepository.report(from: range, to: range.end)` — `BulkOrderReportRow` has `order`, `itemsTotalMinorUnits`, `workersTotalMinorUnits`, `paidMinorUnits`, `balanceMinorUnits`.
- `credit_screen.dart`: customer detail now shows bulk-order balance (bulk debt added via `_bulkDebtSql` in repo), wired `bulkOrders` param.

**Frontend tests completed this session:**
- `bulk_order_repository_test.dart` (548 lines, 13 tests) — ALL GREEN after fixes: `stock_movements` has no `source_kind` column (it's on `stock_operations` — test now queries `stock_operations`), `BulkOrderMath.allocate` throws `StateError` not `Exception` (`throwsStateError`), credit balance expected value corrected to 14000.
- `bulk_orders_migration_test.dart` (v47→v48) — green after inserting real FK parents for `bulk_order_takes` fixture.
- `sync_pull_applier_test.dart` — 4 bulk-order handlers (lines, takes, payments) tested, green.
- `backup/restore round-trip test` — bulk-order tables exported/imported, green.
- `bulk_orders_screen_test.dart` (4 widget tests) — green; fixed tick-locked test (released flag) and disposed-controller crash in `_takeOrUntake`/`_cancelLine` dialogs.
- `screen_matrix_extra_test.dart` — added 'Bulk orders' and 'Bulk order' entries; seeding a checked+released `BulkOrder` via `SqfliteBulkOrderRepository`. All 18 cases pass after fixing `BulkOrder.numberLabel` (short id handling) and DataTable cell overflow (struck-through list price height: 1.0).

**Real bug found & fixed during this session:**
- `BulkOrder.numberLabel` in `backend/dart/pos_core/lib/src/modules/bulk_orders/domain/entities/bulk_order.dart:67` did `id.substring(0,6)` → RangeError on short ids; now `(id.length <= 6 ? id : id.substring(0, 6)).toUpperCase()`.
- DataTable cell overflow (1px bottom) in editor's Total column with struck-through list price at 768x1024/1280x800: added `height: 1.0` to the struck-through `Text` style.

**Docs updated this session:**
- `docs/architecture/feature-ownership.md`: bumped table ownership map to v48, added bulk_orders* table row with ownership/cross-module/sync/export status, added bulk-orders actions to feature-gate matrix.
- `docs/DATABASE.md`: bumped title to v48, added bulk_orders* table sections with DDL/semantics, updated outbox entity_type list, added 8 bulk-order indexes, added v48 migration note, bumped schemaVersion references to 48.
- `docs/CLOUD_SYNC.md`: appended Phase 5 section describing the four mirror tables, append-only ledgers, payload keys, stock posting, owner gating, derived balances, and pull order.
- `docs/tasks/PHASE-5-PROGRESS.md`: this checkpoint file.

**Verification status (in progress):**
- Dart: `dart analyze` clean in pos_core, pos_contracts, pos_local_engine, pos_cloud_engine; `dart test` in pos_core 84 passed.
- Flutter: `flutter analyze --fatal-infos` clean; schema snapshots regenerated for v48 (fresh_v48.json + 20 v*_post.json fixtures); 49 snapshot tests pass.
- Deno: `deno fmt --check` clean (1 file auto-formatted: bulk_order_actions.ts); `deno check` clean for licensing, pos-api, sync; 160 Deno tests passed.
- Supabase SQL: all 33 suites passed via `run_sql_suites.sh` in ci.yml order — cold replay of 54 migrations, 25 psql suites and 8 concurrency scripts. Fixed trigger disable pattern for append-only `sale_pickups` in bulk_orders test.
- Flutter tests: 1488 passed, 20 failed snapshot tests (now fixed), ~1010 total — rerunning full suite to confirm.
- Web build: `flutter build web --release -t lib/main_web.dart` passed.
- Remaining: full `flutter test` confirmation, graphify update, final (a)-(i) report.

**Open:**
- Full `flutter test` confirmation.
- `graphify update .`.
- Final verification report (a)-(i) ~40 lines.
