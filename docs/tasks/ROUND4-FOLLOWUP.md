# LEFTOVERS (state on 2026-12-20 12:35, checked by the architect). Do ONLY these; everything else below is already done.

1. FU1a: test/features/startup/license_check_failure_test.dart is still an empty main(). Restore it and delete the financeRepository line (FU1 a).
2. FU1c: put back 'the same page replayed writes nothing' in test/core/sync/sync_master_data_test.dart (FU1 c).
3. FU2 step 5: the two server sync-branch wrappers (bulk_customer and bulk_customer_price, around line 1865 of 20270121) are NOT done yet.
4. FU2 step 6: the 4 round4_test.sql cases are NOT written yet.
5. FU2 runs: the deno command and run_sql_suites.sh.
6. FU3: all of it (4 chunks, analyze, scratch-file cleanup; also delete prodcat.txt if it is scratch).

Already done (do not redo): FU1b, FU2 steps 1-4, the Flutter ID-reuse test.

# Round 4 review follow-up: items FU1, FU2, FU3 (architect, 2026-12-20, v2)

Round 4 is accepted subject to these 3 items. Do them in order.

## Rules for this follow-up

- **Item names.** These items are FU1, FU2 and FU3. They are NOT Round 4's F1-F3, which are already done. In `docs/tasks/ROUND4-PROGRESS.md`, append new lines `FU1 done — …`, `FU2 done — …` and `FU3 done — …`. Do not edit the existing F1-F3 lines.
- **Git.** No commit, stage, push, reset, checkout, restore or stash. Git is allowed ONLY for:
  - (a) the exact FU1a restore command below;
  - (b) read-only `git --no-optional-locks show HEAD:<path>` to READ the old test bodies named in FU1b/FU1c. Print to the console. Never redirect it to a file from PowerShell.
- **Where commands run.**
  - Every `flutter test` / `flutter analyze` command runs from `C:\Users\www\wholesale_pos\frontend`.
  - Deno runs from the repo root, with the exact CI command: `deno test --allow-env --allow-read backend/supabase/functions/licensing/tests/ backend/supabase/functions/pos-api/tests/ backend/supabase/functions/sync/tests/`
  - SQL suites run from the repo root in Git Bash: `bash backend/supabase/scripts/run_sql_suites.sh` (local Postgres/Docker as before).
- **Fact checked by the architect: v51 and 20270121 have NOT been applied anywhere real.** The owner's app database is still at user_version 50 with no bulk_customers table, and no Supabase project has 20270121. So editing the v51 step and 20270121 in place is safe. No repair migration is needed, and no device holds random-id bulk_customers rows.
- **HEAD.** HEAD is commit 168821f "Round 3: screens, finish and tests", from before Round 4. If a line number below does not match, find the quoted text or the test name instead.

## FU1. Put back 3 test pieces that are still missing

**a) test/features/startup/license_check_failure_test.dart.** The file is currently an empty `main() {}`.

1. Restore it with exactly this command. It is wrapped in cmd so the file stays UTF-8 even when typed in PowerShell:

   ```
   cmd /c "cd /d C:\Users\www\wholesale_pos && git --no-optional-locks show HEAD:frontend/test/features/startup/license_check_failure_test.dart > frontend\test\features\startup\license_check_failure_test.dart"
   ```
2. Delete the line `financeRepository: SqfliteFinanceRepository(db),` (line 24).
3. The file's imports are material_ui, flutter_test, pos_local_engine and main.dart. None of them is finance-specific, so nothing else changes. If analyze still reports an unused or missing import or argument in this file, remove only that.

**b) test/core/sync/supabase_sync_backend_test.dart.** Read HEAD with `git --no-optional-locks show HEAD:frontend/test/core/sync/supabase_sync_backend_test.dart`. Copy the two tests at HEAD lines 198-249 back to the same place:

- `'unsupported entities fail without sending or acknowledging the batch'`, with three changes:
  - `entityType: SyncEntities.financeEntry,` becomes `entityType: 'not_a_real_entity',`;
  - `entityId: 'finance-1',` becomes `entityId: 'x-1',`;
  - the payload map becomes `{'not_a_real_entity': {'id': 'x-1'}}`.
- `'a non-2xx response throws so the rows stay queued'`, unchanged.

**c) test/core/sync/sync_master_data_test.dart.** From `git --no-optional-locks show HEAD:frontend/test/core/sync/sync_master_data_test.dart`, copy the test `'the same page replayed writes nothing'` (HEAD lines 480-489) unchanged. Make it the last test of the group `'pull applies master data newest-wins'`. It uses `applier`, `pageOf` and `cloudProduct`, which still exist in the file.

Run from `frontend\`:

```
flutter test test/features/startup/license_check_failure_test.dart test/core/sync/supabase_sync_backend_test.dart test/core/sync/sync_master_data_test.dart
```

## FU2. Bulk-order customer list: stable ids (fixes a sync jam)

**The bug.** Each till that upgrades to v51 inserts its own bulk_customers rows with random uuids and enqueues them. On the server:

- The second till's row for the same customer breaks the partial unique index `bulk_customers_live_customer`. It stays RETRYABLE forever and blocks that till's outbox.
- A row synced while a cashier is signed in is refused by the owner check.
- The server never seeds its own list, so every new bulk order from a till is refused with "This customer is not on the bulk-order list."

Owner adds on two devices, and prices, have the same random-id problem.

**The fix: one id per entry, the same on every device and on the server.**

- A bulk customer's id is `'bc:' + <shop customer id>`.
- A price's id is `'bcp:' + <shop customer id> + ':' + <product id>`.

1. **Local v51 seed.** In `backend/dart/pos_local_engine/lib/src/database/local_database.dart`, find the bulk_customers seeding: the `SELECT bo.customer_id AS customer_id, MIN(bo.created_by) …` query and its loop, around lines 1398-1432.
   - Replace `final id = uuid.v4();` with `final id = 'bc:${row['customer_id']}';`.
   - Delete the `outboxExists` query, the `if (outboxExists.isEmpty) continue;` line and the `await SyncOutbox.upsertRow(...)` call. The server seeds itself (step 4 below), so v51 enqueues nothing.
   - Delete `const uuid = Uuid();` and any import that becomes unused.
2. **Local repository.** In `backend/dart/pos_local_engine/lib/src/repositories/sqflite_bulk_order_repository.dart`:
   - **Add customer** (around lines 785-797, `final id = _uuid.v4(); await txn.insert('bulk_customers', …)`):
     - Keep the `_liveBulkCustomerId` early return, then use `final id = 'bc:$customerId';`.
     - If a row with that id exists (it can only be soft-deleted, since the live check already returned), UPDATE it to set `deleted_at` to null, `added_by` to userId and `updated_at` to now.
     - Otherwise INSERT as now.
     - Enqueue in both cases, exactly as the current code enqueues after its insert.
   - **New price** (around line 893, `final id = _uuid.v4(); await txn.insert('bulk_customer_prices', …)`):
     - Use `final id = 'bcp:$customerId:${entry.key}';`.
     - If a row with that id exists (soft-deleted), UPDATE `price_minor_units`, set `deleted_at` to null, and update `updated_by` and `updated_at`.
     - Otherwise INSERT. Enqueue as now.
   - Remove `_uuid` if it becomes unused.
3. **pos-api.** In `backend/supabase/functions/pos-api/modules/bulk_orders/bulk_customers.ts`:
   - `saveBulkCustomer`: replace the `db.from("bulk_customers").insert({...})` call (line 117) with:

     ```ts
     db.from("bulk_customers").upsert({ id: `bc:${customerId}`, customer_id: ctx.customerId, pos_customer_id: customerId, added_by: ctx.userId, created_at: now, updated_at: now, deleted_at: null }, { onConflict: "customer_id,id" })
     ```

     `now` is the same ISO timestamp value the current insert uses. Keep the existing "already on the list" check before it.
   - The price insert at line 207: the same pattern, with id `` `bcp:${customerId}:${productId}` ``, `deleted_at: null` and `onConflict: "customer_id,id"`.
4. **Server seed.** In `backend/supabase/migrations/20270121000000_round4.sql`, section I1, insert the statement below directly after the `CREATE UNIQUE INDEX … bulk_customer_prices_live_pair …;` statement.

   The server columns were checked in 20270118: `bulk_orders.pos_customer_id`, `created_by`, `created_at` and `updated_at` are all NOT NULL, and `created_by` is text, the same type as `added_by`.

   ```sql
   INSERT INTO public.bulk_customers (customer_id, id, pos_customer_id, added_by, created_at, updated_at)
   SELECT bo.customer_id, 'bc:' || bo.pos_customer_id, bo.pos_customer_id,
          min(bo.created_by), min(bo.created_at), max(bo.updated_at)
   FROM public.bulk_orders bo
   JOIN public.pos_customers pc
     ON pc.customer_id = bo.customer_id AND pc.id = bo.pos_customer_id
   WHERE bo.pos_customer_id <> 'walk-in'
     AND NOT EXISTS (
       SELECT 1 FROM public.bulk_customers x
       WHERE x.customer_id = bo.customer_id
         AND x.pos_customer_id = bo.pos_customer_id
         AND x.deleted_at IS NULL)
   GROUP BY bo.customer_id, bo.pos_customer_id
   ON CONFLICT (customer_id, id) DO NOTHING;
   ```
5. **Server sync branches.** These are in the same file, in the `pos_sync_apply_inventory_base` copy, around line 1865. On the server, `customer_id` is the tenant uuid and `pos_customer_id` is the shop's customer id. The payload key `customer_id` holds the shop's customer id.
   - In `ELSIF rec.entity_type = 'bulk_customer' THEN`: keep the owner check and the `bc IS NULL` check. Then wrap the existing INSERT like this:

     ```sql
     IF EXISTS (
       SELECT 1 FROM public.bulk_customers
       WHERE customer_id = p_customer
         AND pos_customer_id = bc->>'customer_id'
         AND deleted_at IS NULL
         AND id <> rec.entity_id) THEN
       NULL;  -- already live under another id: accept, no second row
     ELSE
       -- the existing INSERT INTO public.bulk_customers … ON CONFLICT … statement
     END IF;
     ```

     - Use `NULL;`, not `CONTINUE`. The code that marks the sync_mirror row APPLIED runs after the IF/ELSIF chain (around line 2665), and `CONTINUE` would skip it.
     - In that INSERT's `ON CONFLICT … DO UPDATE SET` list, add `added_by = EXCLUDED.added_by,`. Keep the `deleted_at` / `updated_at` updates and the `WHERE public.bulk_customers.updated_at < EXCLUDED.updated_at` guard.
   - In `ELSIF rec.entity_type = 'bulk_customer_price' THEN`: the same wrapper around its existing INSERT, with this condition:

     ```sql
     IF EXISTS (
       SELECT 1 FROM public.bulk_customer_prices
       WHERE customer_id = p_customer
         AND pos_customer_id = bcp->>'customer_id'
         AND product_id = bcp->>'product_id'
         AND deleted_at IS NULL
         AND id <> rec.entity_id) THEN
       NULL;
     ELSE
       -- the existing INSERT INTO public.bulk_customer_prices … statement, unchanged
     END IF;
     ```
6. **Tests.**
   - `backend/supabase/tests/round4_test.sql`, new block (the migrations are already applied when this file runs):
     1. Insert a pos_customer and a bulk_order for that customer, with no bulk_customers row. Then execute the step-4 seed INSERT again, copied verbatim. Assert there is one live row with id `'bc:' || <that pos customer id>`.
     2. As the owner, apply the same `bulk_customer` sync row (id `bc:<id>`) twice for one tenant. Expect exactly one live row, with both sync_mirror rows APPLIED (not RETRYABLE).
     3. Insert a live row with id `'legacy-1'` for a second customer, then apply a `bc:<second id>` sync row. Expect still one live row, and the sync_mirror row APPLIED.
     4. The same as test 2 for a `bulk_customer_price` row with id `bcp:<customer>:<product>`.
   - `frontend/test/core/bulk_orders/bulk_round4_test.dart`:
     1. Upgrade a v50 database that has a bulk order for customer `c-1`. Expect bulk_customers to have id `'bc:c-1'`, and sync_outbox to have no `bulk_customer` row.
     2. The owner removes `c-1` from the list, then adds it again. Expect the same id `'bc:c-1'` to be live, with one pending `bulk_customer` outbox row.
     3. The owner sets a price for `c-1` and product `p-1`. Expect the row id to be `'bcp:c-1:p-1'`.

Run:

1. From `frontend\`: `flutter test test/core/bulk_orders/ test/core/repositories/bulk_order_repository_test.dart test/core/database/`
2. From the repo root: the deno command in the rules.
3. `bash backend/supabase/scripts/run_sql_suites.sh`.

## FU3. The full flutter test on an 8 GB machine

From `frontend\`, run these 4 chunks one after another, with 2 workers. Never include `test/integration/`.

```
flutter test -j 2 test/core
flutter test -j 2 test/features
flutter test -j 2 test/tools test/architecture_test.dart test/app_shell_auth_gate_test.dart
flutter test -j 2 test/widget_test.dart test/flows test/workflows
```

The architect checked the folder. The test folders are core (110 files), features (47), tools (1), flows (1), workflows (1) and integration (2, never run). The only top-level test files are `architecture_test.dart`, `app_shell_auth_gate_test.dart` and `widget_test.dart`. The 4 chunks cover all of them.

Write each chunk's exact pass/fail/skip count into `docs/tasks/ROUND4-PROGRESS.md` on the FU3 line. On a failure, fix the cause and re-run only that file.

Then run `flutter analyze --fatal-infos` once.

Finally, delete these scratch files in the repo root: `badderrors.txt`, `badtests.txt`, `badtests2.txt`, `spec_from_git.txt` and `spec_from_head.txt`. If deletion is refused, write that on the FU3 line.

## Report

Report in one short message:

- FU1/FU2/FU3 done;
- the flutter chunk counts;
- the SQL suite count;
- the deno test count;
- the analyze exit code.
