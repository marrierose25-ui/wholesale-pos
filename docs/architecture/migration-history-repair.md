# Migration-history repair runbook — DEFERRED, DO NOT EXECUTE YET

> **Status: DEFERRED.** The owner has postponed all production migration
> work. Nothing in this file has been run against production. Execute only
> after explicit human authorization for the rollout window.

## Verified remote history (inspected 2026-12-09)

`supabase migration list --linked` against the linked production project
(`aymen`, ref `trcthxyyuapwavzeisvm`) reports:

- `supabase_migrations.schema_migrations` on production records **exactly the
  ten archived migration versions** (`20261031000000` … `20261111000000`,
  the files formerly in `backend/supabase/migrations_archive/`, removed
  2026-12-13; read them with `git show e96873c:backend/supabase/migrations_archive/<file>`).
- The active baseline `20261030000000_production_baseline.sql` is **NOT
  recorded** remotely — production has the schema it snapshots, but no
  migration row for it.
- **No active-chain forward migration is recorded remotely**: nothing from
  `20261125000000` through `20261231000000` (35 files) exists in remote
  history.
- A second project in the org (`import-business`) has zero migrations and
  is not an environment for this repository. No staging project exists.

Re-verify before acting — remote history can change:

```bash
supabase link --project-ref <ref>
supabase migration list --linked
```

## The three distinct operations — do not conflate them

**A. Empty-database cold replay** (`replay_migrations.sh` on a scratch
Postgres): proves the 36 active files compose in order on an empty schema.
It is a development/CI gate only. It says nothing about production and its
result must never be used to justify pushing migrations.

**B. Existing-production reconciliation**: teaching `schema_migrations`
about history that already physically exists, WITHOUT executing DDL.

**C. Applying approved pending forward migrations**: running only the
reviewed, owner-approved subset of forward migrations, in chronological
order.

## Reconciliation procedure (B then C)

### Step 0 — Inspect (read-only)

Run the `migration list` command above and record every row. Confirm the
remote set still matches the verified history above; if it does not, STOP
and re-audit before proceeding.

### Step 1 — Mark archived versions applied

For each of the ten archived versions whose DDL is confirmed present in
production (the baseline export is the evidence), mark it applied WITHOUT
re-running:

```bash
supabase migration repair --status applied <version> --linked
```

Never repair a version whose objects are NOT in production — that would
silently skip real DDL.

### Step 2 — Mark the baseline applied

The baseline DDL must NEVER execute against production (its fail-closed
guard would abort anyway, but do not rely on that):

```bash
supabase migration repair --status applied 20261030000000 --linked
```

### Step 3 — Review pending forward migrations in chronological order

After steps 1–2, `supabase migration list --linked` should show every
active file as pending. The pending set is ALL forward migrations, in
filename order:

- H1 void lifecycle: `20261125000000`, `20261126000000`, `20261127000000`
- Request 2: `20261128000000`, `20261128000001`
- Request 3: `20261201000000` … `20261208000000` (8 files)
- Inventory foundation through POS inventory: `20261209000000` …
  `20261218000000` (10 files)
- Stock operations / procurement / direct purchases: `20261219000000`,
  `20261220000000`, `20261222000000`
- Inventory reference + images: `20261223000000` … `20261226000000`
- Credit & multi-unit: `20261227000000` (mixed payments),
  `20261228000000` (customer credit), `20261229000000` (pack units),
  `20261230000000` (purchase factor + sale factor check),
  `20261231000000` (store auto-picklist + picklist sale link)

Review this list explicitly with the owner. Do NOT blindly run all 36
migrations — the baseline must be reconciled as applied (step 2), never
executed, and each forward migration should be confirmed as still wanted
in the release being deployed.

### Step 4 — Apply approved migrations

Only after owner authorization of the reviewed list:

```bash
supabase db push --linked        # or: supabase migration up --linked
```

`db push` prints the planned list BEFORE applying — verify it matches the
approved set exactly. If it proposes anything unexpected (especially
`20261030000000` or an archived version), abort.

### Step 5 — Verify

```bash
supabase migration list --linked   # every active file shows REMOTE
```

Then spot-check objects that only the new migrations create:

```sql
SELECT proname FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public' AND proname IN
  ('register_device','rate_limit_hit','rate_limit_reset',
   'pos_product_unit_factors','pos_apply_direct_purchase',
   'pos_apply_purchase_receipt');
SELECT to_regclass('public.rate_limit_buckets');
SELECT to_regclass('public.direct_purchase_lines');
SELECT column_name FROM information_schema.columns
WHERE table_schema='public' AND table_name='sale_items'
  AND column_name='unit_factor_milliunits';
```

And confirm key invariants by running the SQL regression suites against a
fresh LOCAL cold replay (never against production directly):
`backend/supabase/tests/h1_void_invariants/`,
`backend/supabase/tests/pos_inventory/pos_inventory_integrity_test.sql`,
`direct_purchase_e2e_test.sql`, `multi_unit_factors_test.sql`.

## Authorization

Every step above that writes to production — `migration repair`, `db push`,
`migration up` — requires explicit owner authorization for that rollout
window. Read-only inspection (`migration list`, catalog SELECTs) does not.

## Rollback note

There is no down-migration. If an applied migration must be reverted,
write a NEW forward migration that undoes it — never edit an applied file.
The two historical files repaired on this branch
(`20261228000000_customer_credit.sql`, `20261229000000_product_pack_units.sql`)
were verified unapplied everywhere before editing; if remote history ever
shows otherwise, restore their committed contents and ship a forward fix.
