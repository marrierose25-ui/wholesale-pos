# Credit / multi-unit remediation — phase reports (Phases 0–3)

Branch `feature/pos-credit-multiunit`. Four phases, one report each, in the
fixed format from `.workbuddy-ai/skills/implementation-agent/SKILL.md` §5.

Everything below was verified **locally**. Production Supabase
(`trcthxyyuapwavzeisvm`) was never contacted.

## Phase map

| Phase | Tasks | Server work | Native work | State |
| --- | --- | --- | --- | --- |
| **0** | sync-apply + grants | `5d15666` — `jsonb_typeof` fix, close unchecked RPC grants | none | complete |
| **1** | 1.1–1.5 sync pull | `20270101000000_credit_pull_columns.sql` | cursor, pull order, orphan handling | complete |
| **2** | 2.1, 2.2, 3.1, 3.2 + native halves of 3.5, 3.7 | `20270102000000_credit_sync_fixes.sql` (customer branch) | v31/v42 ledger repair, backup procurement, loan debtor, MIXED/void guards | complete |
| **3** | 3.3, 3.4, 3.5-server, 3.6, 3.7-server, 3.8, 3.2 psql test | `20270102000000_credit_sync_fixes.sql` (rest), `20270103000000_drawer_repayments.sql` | delete guard, drawer repayments, mixed-tender label | complete |

**One deviation, stated once:** the SQL harness is a throwaway **PostgreSQL
18.6** local cluster, not the `postgres:17` container the CI recipe names —
Docker Desktop returns HTTP 500 on both named pipes for the whole run. The
chain is protocol-compatible, so the assertions are equivalent; the CI
container itself was never exercised.

---

# Phase 0 — sync-apply and grant boundary

```
Task id
0 (no task numbers — the architect's plan numbering was not available;
  this phase is the pre-existing fix round, commits 6bbc5c1 + 5d15666)
```

**Files changed**

- `backend/supabase/migrations/20261231000000_store_auto_picklist.sql` — `jsonb_typeof()` was being handed `->>` (text) inside the audit insert in `pos_sync_apply`, so every sync apply raised and failed.
- `backend/supabase/migrations/20261227000000_sale_payments.sql` — stop granting `service_role` EXECUTE on `pos_create_sale_unchecked` (Request 3 boundary, acceptance check B1).
- `backend/supabase/migrations/20261229000000_product_pack_units.sql` — same grant closure on the same pair.
- `backend/supabase/migrations/20261230000000_purchase_unit_factor_and_sale_factor_check.sql` — same grant closure on the same pair.
- `backend/supabase/tests/request3_acceptance/request3_acceptance_test.sql` — check B1 now asserts `pos_create_sale` is the 13-arg form.
- `.github/workflows/ci.yml` — run `multi_unit_factors_test.sql`; port the Windows `unzip` step from PR #4 so the Flutter verify job can install the SDK.
- `backend/dart/pos_local_engine/lib/src/database/local_database.dart` — create `picklists_sale_id` on fresh installs so fresh and upgraded v41 schemas match; restore the applied v25 upgrade step to its original shape.
- `backend/supabase/functions/deno_shim.d.ts` — `deno fmt` shape (CI fmt gate).

**Tests added**

- `backend/supabase/tests/pos_inventory/multi_unit_factors_test.sql` — new CI gate for multi-unit factor validation.
- `backend/supabase/tests/request3_acceptance/request3_acceptance_test.sql` — B1 rewritten against the 13-arg `pos_create_sale`.

**Red-before output**

Not captured as a standalone run. The defect was found by running the
acceptance gate against the pre-fix tree, where `pos_sync_apply` aborted on
`jsonb_typeof` and every store-auto-picklist sync failed. The failing run was
observed during the fix, not recorded verbatim before it — recorded here rather
than reconstructed.

**Final command results (exact counts)**

| Check | Result |
| --- | --- |
| Flutter analyze `--fatal-infos` | exit 0 |
| Flutter test | 1010 passed, 1 skipped, 0 failed |
| Deno check (3 entry points) | exit 0 |
| Deno tests | 103 passed, 0 failed |
| PG cold replay | 36 migrations applied, exit 0 |
| SQL gates | 19 passed, 0 failed |

**Docs updated**

`docs/architecture/verification-history.md` (baseline + local replay evidence), `docs/DATABASE.md` (v41 note), `docs/architecture/api-action-inventory.md`.

**Could not verify, and why**

- The `postgres:17` container was unreachable (Docker Desktop HTTP 500), so the
  replay ran against a local PostgreSQL 18.6 cluster.
- `dart analyze` in `pos_local_engine` exits 2 on three pre-existing
  `unnecessary_non_null_assertion` warnings at `sqflite_inventory_repository.dart:428`. Recorded, not fixed — the file is untouched by this branch's work.
- `deno fmt --check` fails on line-ending differences in two
  `pos-api/modules/credit/` files — a Windows checkout artifact, pre-existing.

**Questions for the architect**

None. This phase was inherited as a commit range, not re-implemented.

---

# Phase 1 — sync pull round (tasks 1.1–1.5)

```
Task id
1.1–1.5 (pull cursor paging, credit pull columns, client pull order,
          orphan-child handling)
```

**Files changed**

- `backend/supabase/functions/sync/index.ts` — keyset pull cursor per table, `{received_at,id}` and `{seq}` shapes; the sales pull now carries the credit columns including `credit_customer_id`; five lines here also carry task 3.2's `pos_customer` in `MUTABLE_ENTITIES` (they could not be split without an interactive add).
- `backend/supabase/migrations/20270101000000_credit_pull_columns.sql` *(new)* — `pos_customers.received_at` + touch trigger so the table is pullable; `(customer_id, received_at, id)` pull indexes on `pos_customers`, `sale_payments`, `credit_repayments`.
- `frontend/lib/core/sync/sync_gateway_backend.dart` — multi-key cursor round-trip.
- `backend/dart/pos_local_engine/lib/src/sync/sync_pull_applier.dart` — parents before children; an orphan stops the page at its row instead of advancing past it, and is skipped once after 20 consecutive pulls.
- `backend/dart/pos_contracts/lib/src/sync/sync_backend.dart`, `backend/dart/pos_local_engine/lib/src/sync/supabase_sync_backend.dart`, `backend/dart/pos_cloud_engine/lib/src/sync/sync_gateway_backend.dart` — cursor shape contract.
- `.claude/rules/synchronization.md`, `docs/CLOUD_SYNC.md`, `docs/DEVELOPMENT.md`, `backend/supabase/migrations/README.md` — cursor and pull-order documentation.

**Tests added**

- `backend/supabase/functions/sync/tests/pull_cursor_test.ts` — 12 tests: schema-column assertion for every `PULL_TABLES` entry, keyset filter strings for `product_images`/`stocktake_lines`, old/new cursor shapes, server-minted id acceptance, injection quoting, length/control-char rejection.
- `backend/supabase/tests/credit/credit_pull_test.sql` — new SQL gate.
- `frontend/test/core/sync/sync_orphan_pull_test.dart` — 2 tests: child-before-parent retry, 20-strike skip.
- Plus, inside `sync_pull_test.dart`: the multi-key cursor round-trip and the `pos_customers`/`sale_payments`/`credit_repayments` order + shift-summary tests.

**Red-before output**

Not captured as a standalone run before the fix. The failing behaviour was
observed directly: the pull cursor advanced past an orphan child row, and the
credit columns never arrived on a pulled sale.

**Final command results (exact counts)**

| Check | Result |
| --- | --- |
| Flutter analyze `--fatal-infos` | exit 0 (258.8s) |
| Flutter test | 1018 passed, 1 skipped, 0 failed (baseline 1010 + 8 new) |
| Deno check (3 entry points) | exit 0 |
| Deno sync tests | 19 passed, 0 failed (12 new `pull_cursor_test.ts` + 7 `push_security_test.ts`) |
| PG cold replay | 37 migrations applied, exit 0 |
| SQL gates (CI order) | 20 passed, 0 failed |

**Docs updated**

`docs/CLOUD_SYNC.md` (pull cursor + credit pull columns), `docs/DEVELOPMENT.md`, `backend/supabase/migrations/README.md`, `.claude/rules/synchronization.md`.

**Could not verify, and why**

- End-to-end pull against a real Supabase project. The sync edge function is
  covered by Deno unit tests with a recording mock only. A live staging run
  remains for the owner (Task 0.4 staging setup pending).
- The SQL gates only pass when run **in CI order on a fresh replay**; an
  out-of-order run produced two failures from fixture-state ordering, not schema.

**Questions for the architect**

None outstanding.

---

# Phase 2 — ledger repair, backup procurement, and the native credit guards

```
Task id
2.1 (DB-01), 2.2 (DB-02/DB-03), 3.1 (CR-02), 3.2 (CR-03),
3.5 native half (CR-06), 3.7 native half (CR-08)
```

**Files changed**

- `backend/dart/pos_local_engine/lib/src/database/local_database.dart` — v31 rebuilds `inventory_stock_adjustments` with the correct foreign key **before** dropping `stock_movements`, and recreates any missing movement index/trigger after it; v42 does the same, detect-before-act, so an already-damaged install heals on next open.
- `backend/dart/pos_local_engine/lib/src/utils/data_exporter.dart`, `data_importer.dart` — exporter gains the five procurement tables (suppliers, purchase orders, lines, receipts, receipt lines) plus `product_images.sort_order` when present; importer deletes children before parents and inserts after them; a v32+ backup missing any of the five keys is rejected **after** the recovery snapshot is written; a pre-v32 backup restores them empty; a pre-v38 backup has `pack_units_json` cleared.
- `backend/dart/pos_local_engine/lib/src/repositories/sales/cloud_sale_repository.dart`, `.../sync/sync_pull_applier.dart` — a pulled loan sale names the debtor (`credit_customer_id`), not the tenant (`customer_id`).
- `backend/dart/pos_local_engine/lib/src/repositories/sqflite_sale_repository.dart` — MIXED requires at least one payment row; any loan amount, whole or as part of a split, requires a live `pos_customers` row, checked in the same transaction; both void paths compute the post-void outstanding balance and refuse a negative result.
- `backend/supabase/migrations/20270102000000_credit_sync_fixes.sql` *(new)* — `pos_customer` joins `MUTABLE_ENTITIES`; `pos_sync_apply_inventory_base`'s customer branch requires the actor's `pos` feature and applies only when `EXCLUDED.updated_at > stored.updated_at`.
- `tool/database_fixtures/build_historical_fixtures.py` — genuine `v30` (built from `f74cd12`) and `v31_damaged` (pre-fix v31 statements replayed from HEAD) fixtures.
- `frontend/test/fixtures/database/snapshots/*.json` — 19 `v*_post.json` goldens regenerated; the only change in each is `user_version`.
- `docs/demo/demo_seed.json` — regenerated; the demo seeder needed a real debtor.

**Tests added**

- `frontend/test/core/database/stock_ledger_repair_fixture_test.dart` — 17 assertions over the genuine `v30` and `v31_damaged` fixtures.
- `frontend/test/core/database/migration_test.dart` — the v42 group now actually runs (14 passed in that file).
- `frontend/test/core/database/backup_purchasing_test.dart` — 5 tests: round trip, restore onto a device that already has a supplier, pre-v32 backup, current backup missing keys rejected, pre-v38 `pack_units_json` cleared.
- `frontend/test/core/sync/credit_customer_pull_test.dart` — 1 test: a pulled sale with `customer_id=<tenant>` and `credit_customer_id='c-1'` lands as `c-1`.
- `frontend/test/core/repositories/sale_payments_test.dart` — grew to 12 (MIXED without payment rows, LOAN without a customer, LOAN with a deleted customer, MIXED whose loan part has no customer).
- `frontend/test/core/repositories/void_credit_guard_test.dart` — 4 tests: partly repaid loan cannot be voided, unrepaid loan voids, a second live loan keeps the balance non-negative, approving a void request for a repaid loan is refused.

**Red-before output**

Captured for **2.1 only**:

```
FAIL IntegrityError FOREIGN KEY constraint failed
  SQL: DROP TABLE stock_movements_v28
```

That is the v31 damage with a real adjustment row present — the upgrade
aborted and the app could not open the database.

**Protocol deviation, recorded honestly:** for 2.2, 3.1, 3.5 and 3.7 the fix
and its test were written in the same pass, so no failing run was recorded
first. The tests do fail if the guards are removed, but that was not
demonstrated before the fix. Phase 3 restored red-first for every task it
touched.

**Final command results (exact counts)**

| Check | Result |
| --- | --- |
| Flutter analyze `--fatal-infos` | exit 0 (35.8s) |
| Flutter test | 1052 passed, 1 skipped, 0 failed (baseline 1018 + 34 new) |
| pos_local_engine analyze | 3 warnings, exit 2 — the same pre-existing `unnecessary_non_null_assertion` ×3 at `sqflite_inventory_repository.dart:428` |
| pos_cloud_engine analyze | clean |
| Cold replay (Task 3.2, after Docker stayed down) | 38 migrations applied, exit 0 |
| Deno sync tests (Task 3.2) | 19 passed, 0 failed |
| graphify | 6895 nodes, 9981 edges, 321 communities |

**Docs updated**

`docs/DATABASE.md` (v42 entry, backup section), `docs/architecture/verification-history.md`, `docs/tasks/` (TEMPLATE, README, RESUME), `.workbuddy-ai/skills/implementation-agent/SKILL.md`, `CLAUDE.md`.

**Could not verify, and why**

- The SQL gates were **not run** during 2.1/2.2/3.1/3.5-native/3.7-native:
  Docker Desktop returns HTTP 500, so no local PostgreSQL was available and no
  server migration was written for those tasks. With no way to verify a
  migration locally, writing one would have produced unverified SQL against
  the sync-apply path. Task 3.2 was the exception — it was written after the
  local PostgreSQL 18.6 cluster came up.
- Task 3.2 shipped **without** a psql test at this point. "Older `updated_at`
  ignored / newer applied / actor without `pos` rejected" was proven only by
  the migration compiling and the chain replaying. Phase 3 added the missing
  test (3.2a–3.2d).

**Questions for the architect**

None outstanding.

---

# Phase 3 — credit guards, drawer repayments and mixed-tender reporting

```
Task id
3.3 (CR-04), 3.4 (CR-09), 3.5-server (CR-06), 3.6 (CR-07/CR-11/CR-12),
3.7-server (CR-08), 3.8 (CR-13), plus the 3.2 psql test
```

**Files changed**

- `backend/supabase/migrations/20270102000000_credit_sync_fixes.sql` — the customer branch of `pos_sync_apply_inventory_base` now refuses a delete from a non-owner (`Only an owner can remove a customer.`) and refuses a delete while the derived balance is non-zero (`This customer still owes money. Settle the balance first.`), locking the `pos_customers` row first; the `credit_repayment` branch sets `created_by` from the verified actor rather than the payload and re-homes `shift_id` via `pos_ensure_shift` when the cash leg is non-zero; `pos_record_credit_repayment` takes `SELECT … FOR UPDATE` on the customer row and refuses an overpayment (`Repayment exceeds the outstanding balance.`).
- `backend/supabase/migrations/20270103000000_drawer_repayments.sql` *(new)* — five `CREATE OR REPLACE` replacements, each from the **latest** definition in the chain: `pos_credit_customer_balances` (practice money settles nothing), `pos_shift_summary`, `pos_expected_cash`, `pos_shift_counters`, `pos_close_shift_unchecked`. Collections are drawer money in all five. Grants block restates `pos_credit_customer_balances` for `service_role`/`postgres` only.
- `backend/dart/pos_local_engine/lib/src/repositories/sqflite_credit_repository.dart` — a `_repaidSql` constant zeroes demo-actor repayments at all four `SUM` sites; `recordRepayment` refuses cash without an OPEN shift (`Open the register before taking cash.`).
- `backend/dart/pos_local_engine/lib/src/repositories/sqflite_shift_repository.dart` — one-line demo exclusion in the credit-collections query.
- `backend/dart/pos_contracts/lib/src/utils/sale_tender.dart` *(new)* + `pos_contracts.dart` barrel export — `SaleTender.describe`, one formatter so both surfaces agree.
- `backend/dart/pos_contracts/lib/src/repositories/credit_repository.dart`, `backend/dart/pos_cloud_engine/.../cloud_credit_repository.dart` — `deleteCustomer` gains `{required String actorUserId}`.
- `backend/supabase/functions/pos-api/modules/credit/credit_actions.ts` — `delete_credit_customer` takes the actor and returns 409 while the balance is non-zero.
- `backend/supabase/functions/pos-api/shared/authorization.ts` — `delete_credit_customer` moves to `OWNER_ONLY`.
- `frontend/lib/features/credit/credit_screen.dart`, `frontend/lib/features/customers/customers_screen.dart` — pass the acting user to `deleteCustomer`; surface the server's refusal.
- `frontend/lib/features/dashboard/sales_by_day_screen.dart`, `frontend/lib/features/sales/sale_details.dart` — call `SaleTender.describe` instead of their own `switch`es.
- `.github/workflows/ci.yml` — run `credit_guards_test.sql` and `credit/concurrency.sh` as gates.
- `backend/supabase/migrations/README.md` — the two new migrations listed.
- `docs/demo/demo_seed.json` — regenerated for the demo debtor.

**Tests added**

- `backend/supabase/tests/credit/credit_guards_test.sql` *(new)* — 38 assertions: 3.3a–c, 3.5a–e, 3.6/3.6b–d, 3.7a–e, 3.4 setup + 3.4a–f, 3.2a–d.
- `backend/supabase/tests/credit/concurrency.sh` *(new)* — ordering A (two sessions race a full repayment; exactly one wins, the loser sees `Repayment exceeds the outstanding balance`, balance 0, one row) and ordering B (two devices each push half via `sync_mirror` + `pos_sync_apply`; both stored exactly once, balance 0, no push left un-`APPLIED`).
- `frontend/test/core/repositories/credit_repayment_shift_test.dart` *(new)* — 7 tests: cash with no shift refused, with a closed shift refused, with an open shift recorded, bank-only needs no shift, mixed needs the shift for its cash leg, a demo collection is not in the drawer, a demo collection does not reduce the real balance.
- `frontend/test/features/sales/mixed_tender_label_test.dart` *(new)* — 7 widget tests over a real in-memory `LocalDatabase`: `Cash 10.00 Br` / `Bank 5.00 Br` / `Loan 3.00 Br` for a 1000+500+300 sale, the single-tender forms, and `Mixed` for a header-only sale.
- `backend/supabase/functions/pos-api/tests/router_test.ts` — CR-04 group for the owner-only delete and the 409.

**Red-before output**

Captured for every task in this phase.

```
FAIL 3.4a expected cash includes the collection: got 2500, want 2900
```

```
3.6 native: 5 of 7 failing
  drawer 3000, want 1000
  balance 3000, want 5000
```

```
FAIL 3.4f settles no real debt
```

The 3.4f red was a genuine design find: the server's balance function counted
demo repayments, so a training account could pay down a real debt. The fix is
section 0 of `20270103000000_drawer_repayments.sql`.

Two spec-driven red runs are worth recording because the *test* was wrong, not
the code: `Mixed sale amount paid must equal cash + bank collected.` proved
`pos_create_sale`'s `p_amount_paid` must equal cash+bank (the 13-argument
order is `… p_discount, p_amount_paid, p_customer_name, p_sale_id, p_payments,
p_credit_customer_id`), and the 3.8 widget tests initially expected
`Cash 1,000` / `700.00 Br` until a probe showed the row renders
`Cash 7.00 Br` — `MoneyUtils.formatBr` takes minor units.

**Final command results (exact counts)**

Run on a fresh cold replay, gates in CI order.

| Check | Result |
| --- | --- |
| Flutter analyze `--fatal-infos` | **exit 0 — no issues** (63.8s) |
| Flutter test | **1068 passed, 1 skipped, 0 failed** (8m50s) |
| pos_core analyze | clean — no issues |
| pos_contracts analyze | clean — no issues |
| pos_local_engine analyze | **3 warnings, exit 2** — the same pre-existing `unnecessary_non_null_assertion` ×3 at `sqflite_inventory_repository.dart:428` (file untouched; confirmed via `git status`) |
| pos_cloud_engine analyze | clean — no issues |
| Deno check (`pos-api`, `sync`, `licensing`) | exit 0 — all 3 pass |
| Deno tests | **118 passed, 0 failed** (pos-api 83, sync 19, licensing 16) |
| PG cold replay | **exit 0 — 39 migrations applied** |
| SQL gates in CI order | **22 passed, 0 failed** |
| SQL assertions | **322 PASS, 0 FAIL** across 15 suites |
| `credit_guards_test.sql` | **38 PASS, 0 FAIL** |
| `credit/concurrency.sh` | **ALL PASSED** |
| graphify | 7372 nodes, 10609 edges, 365 communities (up from 6895) |

**Docs updated**

`docs/CLOUD_SYNC.md` (Phase 3 hardening subsection), `docs/api/pos-api.md` (Credit Module table + action counts), `backend/supabase/migrations/README.md`, `docs/tasks/RESUME.md`, `docs/architecture/verification-history.md`, `docs/tasks/TASK-3.3…3.8-*.md` (the architect's specs, written verbatim).

**Could not verify, and why**

- Production and staging, by design (§1 production lockdown). Nothing was
  deployed and no Supabase command was run.
- `pos_local_engine`'s three analyzer warnings are pre-existing and in a file
  this phase does not touch.
- `request3_acceptance` passes on a fresh replay but not in a repeated sweep —
  it does a global `DELETE FROM sale_items` that earlier inventory suites leave
  referenced by `stock_movements`. Pre-existing ordering coupling, not a
  regression.
- The `pos_cloud_engine` half of the 3.3 delete contract has no test: that
  package has no test directory.

**Questions for the architect**

Two, both non-blocking:

1. `pos_ensure_shift` **auto-creates** an OPEN shift rather than refusing, so
   the server rule for a cash leg is "a shift exists", while the native rule is
   "an existing shift is open". That asymmetry is intentional and matches the
   spec, but it should be written down rather than left implicit.
2. 3.4's demo-collection case required fixing the *balance* function, which
   sits outside the literal 3.4 text. It was treated as in scope because the
   red test demanded it — a training account must not be able to pay down a
   real debt. Flagging it so the widened scope is on the record.

---

## Cross-phase notes

**Test-count trajectory**

| Point | Flutter passed | Skipped | Failed | Deno | Migrations | SQL gates |
| --- | --- | --- | --- | --- | --- | --- |
| Phase 0 baseline | 1010 | 1 | 0 | 103 | 36 | 19 |
| Phase 1 | 1018 | 1 | 0 | 19 sync | 37 | 20 |
| Phase 2 | 1052 | 1 | 0 | 19 sync | 38 | — |
| Phase 3 | **1068** | **1** | **0** | **118** | **39** | **22** |

**Things that will bite the next agent**

1. The `psql` on `PATH` is a shim forwarding into a Docker container. The real
   client must come first: `export PATH="/c/Program Files/PostgreSQL/18/bin:$PATH"`.
   Without it the replay "succeeds" with a Docker error and applies nothing.
2. The `pos_customer` branch lives in `pos_sync_apply_inventory_base`, not in
   the 3-arg `pos_sync_apply` wrapper. Replacing the wrapper changes nothing.
3. `PRAGMA legacy_alter_table` does **not** stop SQLite rewriting `REFERENCES`
   on `ALTER TABLE RENAME`, and indexes/triggers always die with the renamed
   table. Verified on 3.53.1. Do not "fix" a rebuild by wrapping it in that
   pragma.
4. `inventory_stock_adjustments.conflict_id` is UNIQUE — a second adjustment
   needs its own `inventory_sync_conflicts` row.
5. `inventory_sync_conflicts` requires `details`, `status`, `received_at`.
6. `direct_purchase_lines` has no `line_total_minor_units` column.
7. A v32+ backup must carry the five procurement keys or the importer rejects
   it — checked *after* the recovery snapshot is written, so a rejected file
   still leaves a way back.
8. `saveSale` refuses a LOAN without a live customer. Any new test that builds
   a loan sale needs a seeded `pos_customers` row; the demo seeder needs a
   real debtor.
9. `pos_users.permissions` is a jsonb **object** (`{"pos": true}`) tested with
   the `?` operator — not an array.
10. `pos_ensure_shift` auto-creates an OPEN shift rather than refusing.
11. `pos_create_sale`'s `p_amount_paid` must equal cash+bank for MIXED.
12. The SQL gates only pass **in CI order on a fresh replay**; a repeated sweep
    against the same database fails on fixture-state ordering.
13. On this Windows host `TMPDIR` holds a drive path, which the sandbox's
    safe-delete `rm` shim rejects — a script ending in `rm -rf "$TMP"` exits 1
    even when every assertion passed. CI (Linux, `TMPDIR` unset) is unaffected.
