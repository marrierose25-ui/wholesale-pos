# ROUND3-B progress

- [x] B1 workers' price: local v50 column, `Product.workersPriceMinorUnits` +
  `workersPriceForUnitIndex` (round-half-up chain math), sqflite repository,
  sync pull/push, cloud product model, pos-api create/update/list, Inventory
  wizard field, bulk-order line autofill (snapshot per line)
- [x] B2 bulk-order Paid step: `paid_step_at`/`paid_step_by` locally and on the
  server, `markPaidStep`, Release guard ("Check and mark the order paid
  first."), `BulkOrderStep` derivation (created → checked → paid → released →
  finished → cancelled)
- [x] B3 cash-movement voids: local + server void columns, request/approve/
  reject repository methods, pending list, drawer filters, pos-api actions
  (`request_cash_void`, `approve_cash_void`, `reject_cash_void`), privileged
  SQL functions, audit rows
- [x] B4 sale edits: `sale_revisions` / `sale_payment_changes` tables, local
  `editSale` transaction (stock diff, totals, payment deltas dated now,
  revision, audit, one `sale_edit` outbox row), server core + `edit_sale`
  action
- [x] B5 register by day: `RegisterDay` model, `getRegisterDay`,
  `listRegisterDays` (grouped, one query), `getCashMovements` date filter,
  drawer carry-over
- [x] B6 SQL + tests: `20270120000000_round3.sql`, `round3_test.sql`, ci.yml
  step, pos-api action policies, red-first Dart tests
- [x] Server completion (review 2026-12-17, migration `20270120` rewritten in
  place; assembly sources in `backend/supabase/scripts/round3/`):
  - S1 `pos_register_day(s)` rewritten for the Addis calendar day with the
    local RegisterDay field set; `pos_register_drawer_at` gives the all-time
    drawer bound so drawer_end(d) = drawer_start(d+1); one grouped query for
    the range; pos-api actions + Deno tests use date params.
  - S2 `pos_shift_summary` / `pos_expected_cash` / `pos_shift_counters` /
    `pos_close_shift_unchecked` copied forward with the APPROVED-void
    exclusion on every cash_movements sum; void request refuses blank
    reasons and PENDING/APPROVED rows; the "done in the SQL suite" comments
    are gone.
  - S3 `sale_revisions` / `sale_payment_changes` rebuilt tenant-scoped like
    `sale_payments` ((customer_id, id) PK, FKs, received_at, RLS, grants,
    (customer_id, sale_id) index); every lookup filters customer_id; pull
    already tenant-filters.
  - S4 `pos_sale_edit_apply_core` performs the edit: recomputes from
    lines + payments (client totals ignored), refusals (voided, pending
    void, stale revision, insufficient stock, below collected, loan
    walk-in), sale_items/payments rewritten (unchanged ids kept), stock
    diff via the shared `pos_apply_stock_operation` with source_kind
    'SALE_EDIT' (cost-bearing returns), payment deltas dated now, full
    before/after JSON, idempotent replay.
  - S5 sync: `sale_edit` entity branch (per-entry rejection on refusal);
    `pos_bulk_order_save_core` carries paid_step_at/by (one-way) with
    payload/json so a released offline save never jams; products upsert
    carries workers_price_minor_units; cash-movement apply allows PENDING
    void data but strips APPROVED/REJECTED decisions.
  - S6 pull applier: cash_movements void columns (insert + refresh),
    sales.edited_at/edit_count, bulk_orders paid step, and the
    sale_revisions rewrite (revision_no > edit_count → rewrite lines +
    payments + totals from after_json; stock arrives via pulled movements,
    never double-posted). Tested in `sale_edit_pull_test.dart`.
  - S7 `round3_test.sql` extended to behaviour: release guard (refused /
    one-save / sync), zero-cash paid, void request→approve→drop /
    reject→keep / cashier refusal / blank reason, full edit matrix incl.
    wrong client totals ignored, idempotent replay, cross-tenant + RLS,
    drawer continuity.
  - S8 Deno: `edit_sale` envelope + refusal surface; register_day(s) date
    params (`round3_actions_test.ts`).
- [x] docs: DATABASE.md v50, migrations README, docs/api/pos-api.md,
  docs/architecture/api-action-inventory.md, docs/CLOUD_SYNC.md
- [x] final verification runs (a)–(i):
  - `flutter analyze --fatal-infos` — No issues found (frontend, full repo
    clean); one unused-import fix in `round3_migration_test.dart`.
  - `flutter test` (frontend, full suite): 1562 passed, 1 skipped, 0 failed.
  - `flutter test` (pos_core): 91 passed, 0 skipped, 0 failed.
  - `flutter build web --release -t lib/main_web.dart` — Built build\web.
  - Deno checks + pos-api router tests: passed (earlier in phase).
  - v50 migration + schema snapshots + demo seed refresh: passed (earlier).
  - `graphify update`: rebuilt (9668 nodes, 14214 edges, 444 communities).
- [x] Server verification (review round 2):
  - SQL suites: `pg17-replay` container created and
    `backend/supabase/scripts/run_sql_suites.sh` run — baseline replay
    FAILED as predicted (`pos_expected_cash(uuid, timestamptz) does not
    exist`); after the rewrite: **35 passed, 0 failed** (all suites incl.
    replay, `round3_test.sql` behaviour matrix, licensing concurrency,
    security default privileges, bulk orders — the bulk-orders suite now
    marks Paid before Release, matching the new invariant).
  - `flutter analyze --fatal-infos`: No issues found.
  - Full `flutter test` (frontend): **1566 passed, 1 skipped, 0 failed**
    (1562 + 4 new `sale_edit_pull_test.dart` cases).
  - pos_core: **91 passed, 0 skipped, 0 failed**.
  - Deno `check` (pos-api + sync): clean; `deno test` (pos-api):
    **128 passed, 0 failed** (incl. the new `round3_actions_test.ts`).
  - `flutter build web --release -t lib/main_web.dart`: built OK.
  - graphify rebuilt.
  - Local schema (SQLite v50) unchanged by the server round — schema
    snapshots untouched.
  - Note: `request2_licensing/concurrency.sh` fails ONLY under the local
    sandbox (its `rm -rf "$TMP"` cleanup hits the safe-delete guard on a
    Windows drive prefix); with a relative TMPDIR it passes. CI is
    unaffected.
  - Follow-up fix: Workers' Price made optional in `ProductWizardV2`
    (empty → 0; label "(optional)"); validation only rejects non-numeric
    input. Required field blocked the pre-existing wizard tests and forced
    legacy users to enter the new value. `inventory_ui_test.dart` updated:
    `ensureVisible` before below-the-fold taps and pack-row field indices
    shifted for the new step-1 field.
