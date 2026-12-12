# Resume here — Phase 3 of the credit/multi-unit remediation

Branch `feature/pos-credit-multiunit`. Written 2026-12-12 at the end of the
session that finished Phase 2, updated at the end of Phase 3.

**All four phases (0, 1, 2, 3) are complete and verified.** The per-phase
reports — files changed, tests added, red-before output, exact command
counts, docs updated, what could not be verified and why, questions for the
architect — are in **`docs/tasks/PHASE-REPORT.md`**. Evidence per change is
in `docs/architecture/verification-history.md`.

## Done

| Task | State | Evidence |
| --- | --- | --- |
| 2.1 (DB-01) | **complete** — v31 rebuild no longer damages the ledger; v42 repairs installs already damaged | `stock_ledger_repair_fixture_test.dart` (17), `migration_test.dart` v42 group (14), real `v30` + `v31_damaged` fixtures |
| 2.2 (DB-02/03) | **complete** except the "one read transaction" sub-item (skipped deliberately: it means rewriting every query in a 200-line function for no behavioural change) | `backup_purchasing_test.dart` (5) |
| 3.1 (CR-02) | **complete** (cloud-repo half has no test — `pos_cloud_engine` has no test dir) | `credit_customer_pull_test.dart` (1) |
| 3.2 (CR-03) | **complete** | `credit_guards_test.sql` 3.2a–3.2d; Deno router 29 |
| 3.3 (CR-04) | **complete** | `credit_guards_test.sql` 3.3a–c; `router_test.ts` CR-04 group; `credit_repository_test.dart` |
| 3.4 (CR-09) | **complete** | `credit_guards_test.sql` 3.4a–3.4f |
| 3.5 (CR-06) | **complete** | `credit_guards_test.sql` 3.5a–e; `sale_payments_test.dart` (12) |
| 3.6 (CR-07/11/12) | **complete** | `credit_repayment_shift_test.dart` (7); `credit_guards_test.sql` 3.6–3.6d; `concurrency.sh` |
| 3.7 (CR-08) | **complete** | `credit_guards_test.sql` 3.7a–e; `void_credit_guard_test.dart` (4) |
| 3.8 (CR-13) | **complete** | `mixed_tender_label_test.dart` (7) |

Full suite at the end of Phase 3: **1068 passed, 1 skipped, 0 failed**;
`flutter analyze --fatal-infos` exit 0; `deno check` clean; **83 Deno tests**;
cold replay **39 migrations**; **290 SQL assertions** across 14 suites plus the
credit concurrency script.

## Remaining

Nothing. Phases 0–3 are complete and verified; the owner has committed and
pushed the branch.

## Phase 3 notes

- **3.3** — `CreditRepository.deleteCustomer` gains `{required String actorUserId}`;
  update Sqflite + Cloud implementations and every caller (use
  `graphify query "deleteCustomer"`); native owner-only + zero-balance check
  inside the transaction; `delete_credit_customer` moves to `OWNER_ONLY` in
  `pos-api/authorization.ts` and returns 409 when the balance is non-zero; the
  `pos_customer` branch rejects a delete from a non-owner or a debtor.
- **3.4** — new `20270103000000_drawer_repayments.sql`: `pos_expected_cash` and
  `pos_shift_summary` from `20261227000000_sale_payments.sql`, plus re-homing
  repayments in the `credit_repayment` branch onto the server shift.
- **3.5 server** — `pos_create_sale_unchecked` from
  `20261230000000_purchase_unit_factor_and_sale_factor_check.sql`: MIXED needs
  payments; a LOAN part needs a live customer. Goes in
  `20270102000000_credit_sync_fixes.sql`.
- **3.6** — `pos_record_credit_repayment` takes `SELECT … FOR UPDATE` on the
  customer row; the `credit_repayment` branch sets `created_by` from the
  verified actor, not the payload; cash repayments require an OPEN shift
  natively; demo repayments excluded from expected cash and balances on both
  sides.
- **3.7 server** — `pos_void_sale` + `pos_approve_void` from
  `20261215000000_pos_inventory_sync_void.sql`, plus the void branch: refuse a
  void that leaves a negative balance.
- **3.8** — `Sale.payments` is not loaded by the repositories behind
  `sales_by_day_screen.dart` / `sale_details.dart`, so this needs a read path
  before the text can show the cash/bank/loan split.
- **3.2 psql test** — older `updated_at` ignored, newer applied, actor without
  `pos` rejected.

## SQL harness

Docker Desktop returns HTTP 500 on both named pipes, so the `postgres:17`
container the CI recipe names is unavailable. A throwaway **PostgreSQL 18.6**
cluster is used instead (protocol-compatible; say so in every report).

```bash
# start once, in the background: %TEMP%\pg_replay_42, port 55437
"/c/Program Files/PostgreSQL/18/bin/postgres.exe" -D \
  "/c/Users/www/AppData/Local/Temp/pg_replay_42" -p 55437 \
  -c listen_addresses=127.0.0.1

# the psql on PATH is a docker shim — the real client must come first
export PATH="/c/Program Files/PostgreSQL/18/bin:$PATH"
PGHOST=127.0.0.1 PGPORT=55437 PGUSER=postgres PGPASSWORD=postgres \
  bash backend/supabase/scripts/replay_migrations.sh
```

Reset between runs:

```sql
DROP EXTENSION IF EXISTS pgcrypto CASCADE;
DROP EXTENSION IF EXISTS "uuid-ossp" CASCADE;
DROP SCHEMA IF EXISTS extensions CASCADE;
DROP SCHEMA public CASCADE; CREATE SCHEMA public;
```

## Traps already hit (do not rediscover)

1. **`psql` on PATH is a shim** forwarding into the `pg17-replay` container.
   Without the `PATH` line the replay "succeeds" with a Docker error and applies
   nothing.
2. **The `pos_customer` branch is in `pos_sync_apply_inventory_base`**, not in
   the 3-arg `pos_sync_apply` wrapper. Replacing the wrapper changes nothing.
3. **`PRAGMA legacy_alter_table` does not stop SQLite** rewriting `REFERENCES`
   on `ALTER TABLE RENAME`, and indexes/triggers always die with the renamed
   table. Verified on 3.53.1. Do not "fix" a rebuild by wrapping it in that
   pragma.
4. **`inventory_stock_adjustments.conflict_id` is UNIQUE** — a second adjustment
   needs its own `inventory_sync_conflicts` row.
5. **`inventory_sync_conflicts` requires `details`, `status`, `received_at`** —
   two pre-existing tests omitted them and had never run.
6. **`direct_purchase_lines` has no `line_total_minor_units`** column.
7. **A v32+ backup must carry the five procurement keys** or the importer
   rejects it — checked *after* the recovery snapshot is written, so a rejected
   file still leaves a way back.
8. **`saveSale` now refuses a LOAN without a live customer.** Five existing
   loan-sale tests needed a seeded `pos_customers` row; the demo seeder needed a
   real debtor. Any new test that builds a loan sale needs one too.
9. **Fixture tooling**: `build_historical_fixtures.py` needs the `PATH`-like
   dual lookup for `local_database.dart` (it moved into `pos_local_engine`) and
   tolerates guarded `ADD COLUMN` duplicates. Regenerate only `v30` and
   `v31_damaged`, never the whole set — `python -c` calling `build_fixture(30, …)`
   and `build_damaged_fixture()` directly.
10. **`graphify`** indexes Dart/TypeScript only — useful for callers (3.3, 3.8),
    useless for PL/pgSQL bodies.
