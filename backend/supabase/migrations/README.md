# Server migration history

`backend/supabase/migrations/` is the ONLY active migration directory. The
Supabase CLI applies every `*.sql` here, in filename order, and records each
in `supabase_migrations.schema_migrations`.

## Active chain (in order — 57 files)

| File | Represents |
| --- | --- |
| `20261030000000_production_baseline.sql` | Complete production schema snapshot (read-only declarative export, 2026-11-24), BEFORE the H1 migrations. Fail-closed: aborts on a populated schema. |
| `20261125000000_void_settles_pending_requests.sql` | H1 — void lifecycle hardening; verify production status from remote migration history |
| `20261126000000_void_request_insert_lock.sql` | H1 — void-request locking; verify production status from remote migration history |
| `20261127000000_void_request_sale_fk.sql` | H1 — void-request sale foreign key; verify production status from remote migration history |
| `20261128000000_register_device_unlimited.sql` | Request 2 — atomic unlimited-device `register_device` RPC |
| `20261128000001_rate_limit_buckets.sql` | Request 2 — durable rate limiting |
| `20261201000000_actor_authorization.sql` | Request 3 — device licence vs. human actor authorization and ledger protection |
| `20261202000000_request3_acceptance.sql` | Request 3 — checked RPC grants, retryable sync outcomes, multi-actor finance, owner-bootstrap concurrency |
| `20261203000000_request3_corrections.sql` | Request 3 — owner-bootstrap credential verification, offline finance lifecycle replay, quarantine recovery |
| `20261204000000_request3_financial_integrity.sql` | Request 3 — atomic cash-leg uniqueness and safe legacy-reversal reconciliation |
| `20261205000000_request3_legacy_reversal_safety.sql` | Request 3 — bidirectional legacy-reversal matching and actor-evidence safeguards |
| `20261206000000_request3_late_reversal_dedup.sql` | Request 3 — late-arriving reversal deduplication and audited operator reconciliation |
| `20261207000000_request3_reason_drift_audited_link.sql` | Request 3 — reason-drift safety and audited manual reversal linking |
| `20261208000000_request3_manual_link_amount.sql` | Request 3 — exact amount equality for manual legacy-reversal links |
| `20261209000000_inventory_foundation.sql` | Inventory foundation — `stores` + `store_inventory` cloud tables (tombstone deletes), `pos_products` cost price/image; rides the `sync_mirror` → `pos_sync_apply` path |
| `20261210000000_inventory_sync_apply.sql` | Inventory sync — `pos_sync_apply` gains `store`, `store_inventory`, `product_image` branches; atomic image persistence in the web product-creation RPC |
| `20261211000000_inventory_integrity.sql` | Inventory integrity — composite FKs + non-negative quantity CHECKs on `store_inventory`, RESTRICT deletes |
| `20261212000000_pos_store_eligibility.sql` | POS inventory — explicit fail-closed direct-deduction store classification and tenant-aware original-store references on sale lines |
| `20261213000000_pos_stock_movement_ledger.sql` | POS inventory — durable idempotent stock movements, balance-write guards, movement sequencing, persisted inventory conflicts |
| `20261214000000_pos_inventory_sale.sql` | POS inventory — transactional inventory-aware cloud sales, dependency checks, conflict status reporting |
| `20261215000000_pos_inventory_sync_void.sql` | POS inventory — inventory-aware synchronization, applied-only movement feeds, owner conflict resolution, idempotent void restoration |
| `20261216000000_pos_inventory_conflict_resolution.sql` | POS inventory — owner acknowledgement releases a sale's sync hold only after all line conflicts resolve; never mutates stock |
| `20261217000000_pos_store_sync_owner_gate.sql` | POS inventory — store direct-deduction classification is owner-only on the sync path too |
| `20261218000000_pos_inventory_physical_reconciliation.sql` | POS inventory — owner reconciliation records physically counted stock via an immutable adjustment ledger |
| `20261219000000_stock_operations_sync.sql` | Stock operations — `stock_operations`/`stocktake_lines` mirrors, non-sale movement kinds, adjustment/transfer/stocktake sync |
| `20261220000000_procurement_sync.sql` | Procurement — `suppliers`, `purchase_orders`/`_lines`, `purchase_receipts`/`_lines` mirrors + `pos_apply_purchase_receipt` |
| `20261222000000_direct_purchase_sync.sql` | Direct purchases — `direct_purchases`/`_lines` mirrors + `pos_apply_direct_purchase` (note: no `20261221…` file exists; numbering gap is intentional) |
| `20261223000000_inventory_reference_foundation.sql` | Inventory reference — cloud parity for local v34: product weight/description/image, tenant-unique SKU, store codes, categories |
| `20261224000000_multi_store_inventory_product.sql` | Multi-store product creation — `pos_create_inventory_product_multi` RPC (atomic product + opening stock across stores) |
| `20261225000000_inventory_reference_hardening.sql` | Inventory reference — safe cloud paging (`pos_list_inventory_page`) and atomic set-on-hand |
| `20261226000000_inventory_images.sql` | Product images — `pos_replace_product_images` ordered photo-set replacement, tombstone deletes |
| `20261227000000_sale_payments.sql` | Mixed payments — `sale_payments` tender allocation (CASH/BANK/LOAN), derived `sales.payment_method` |
| `20261228000000_customer_credit.sql` | Customer credit — `pos_customers` directory + `credit_repayments` ledger; replaces `pos_create_sale` with the 13-arg signature (adds `p_payments`, `p_credit_customer_id`) |
| `20261229000000_product_pack_units.sql` | Carton/Piece — `pos_products.pack_units_json`, `sale_items.unit_factor_milliunits`, unit-aware `pos_apply_stock_movement`/`pos_create_sale_unchecked` |
| `20261230000000_purchase_unit_factor_and_sale_factor_check.sql` | Multi-unit cloud validation — `direct_purchase_lines.unit_factor_milliunits`, `pos_product_unit_factors` helper, server-side factor validation in `pos_create_sale_unchecked` and `pos_apply_direct_purchase` |
| `20261231000000_store_auto_picklist.sql` | Warehouse auto-picklist — `stores.auto_picklist` (owner-gated like `pos_direct_deduction`), `picklists.sale_id` sale link carried through `pos_sync_apply_inventory_base`, `pos_sync_apply` owner-gate/propagation/audit for the new flag |
| `20270101000000_credit_pull_columns.sql` | Credit pull columns — `pos_customers.received_at` + touch trigger so the table can be pulled; `(customer_id, received_at, id)` pull indexes on `pos_customers`, `sale_payments`, `credit_repayments` |
| `20270102000000_credit_sync_fixes.sql` | Credit sync fixes — `pos_sync_apply_inventory_base` branch work: `pos_customer` is mutable and applies newest-wins with a `pos` feature check; `credit_repayment` takes the resolved actor as `created_by` and re-homes the cash leg onto the server shift; `pos_record_credit_repayment` locks the customer row and refuses an overpayment; a void that would strand a repayment is refused |
| `20270103000000_drawer_repayments.sql` | Drawer repayments — `pos_credit_customer_balances` excludes practice money from the derived balance; `pos_expected_cash`, `pos_shift_summary` and `pos_shift_counters` count collections as drawer money; `pos_close_shift_unchecked` includes them in the expected cash |
| `20270104000000_picklist_unit_fixes.sql` | Picklists and multi-unit — void (direct and approved) tombstones the voided sale's open auto-picklist (completed lists kept, audited); a `pos`-only actor may sync the sale-linked PENDING auto-picklist; product sync refuses a unit-factor change once stock or movements exist; `pos_product_summary` sums in smallest units and returns `unit`. Helpers `pos_pack_factor_chain`, `pos_pack_smallest_unit`, `pos_cancel_sale_picklists` |

| `20270105000000_device_revocation_sticky.sql` | Sticky device revocation (SEC-01 A) — `register_device` returns `device_revoked` instead of reviving a revoked fingerprint; new service_role-only `pos_reactivate_device(registration_id, customer_id)` (tenant check, license-row lock, latest-revoked row) backs pos-api's owner-only `reactivate_device` |
| `20270106000000_revoke_default_privileges.sql` | Default privileges (SEC-02) — revokes every `anon`/`authenticated` grant on public tables, sequences and functions, and stops new public tables/sequences/functions from granting them anything. `service_role`/`postgres` untouched. |
| `20270107000000_security_hygiene.sql` | Session hygiene (SEC-06) — trigger `pos_users_bump_token_on_disable` bumps `token_version` when a user is deactivated or deleted by any path, so their sessions end |
| `20270108000000_sync_business_time.sql` | Business time (BIZ-01) — `pos_sync_apply_inventory_base` restamps a newly synced sale (and its tenders) or cash movement with the till's `created_at`, clamped to [now − 7 days, now + 10 minutes] by `pos_clamp_business_time`; replays and browser sales keep the booking time |
| `20270109000000_void_refunds_returns.sql` | Void refunds and return lists (owner decisions 2026-12-13) — `credit_repayments_amount_check` allows a negative row only for a `refund:` id; `pos_void_refund_amount` quotes a void's refund; `pos_refund_for_void` writes it on the actor's open shift inside `pos_void_sale` / `pos_approve_void` (replacing the CR-08 refusal); `pos_cancel_sale_picklists` adds a PENDING `return:` list for a completed sale picklist; the sync base stops refusing part-repaid void requests and refuses device-pushed refunds |
| `20270110000000_unit_chain_rescale.sql` | Unit sizes may change on a stocked product (owner decision 2026-12-13, replaces MU-02) — `pos_pack_total_factor`, `pos_rescale_milliunits`, `pos_update_product_unit_chain` (web: new pack units plus per-store `ADJUSTMENT` operations and reorder rescale keeping the biggest-unit count, refused while a DRAFT stocktake lists the product); the sync base stops refusing a device's chain change |
| `20270111000000_web_stock_operations.sql` | Web stock operations (web/app parity, 2026-12-13) — `pos_confirm_stocktake` posts a DRAFT stocktake for pos-api with the native stale-count guard under row locks; idempotent on a posted stocktake |
| `20270112000000_web_procurement.sql` | Web procurement (web/app parity, 2026-12-13) — `pos_web_save_supplier`, `pos_web_set_supplier_archived`, `pos_web_save_purchase_order`, `pos_web_transition_purchase_order` hold the native supplier/PO rules for pos-api; `pos_sync_apply_inventory_base` now drops a draft's lines that a native push no longer carries before upserting, so re-editing a synced draft no longer fails on the one-line-per-product key |

| `20270113000000_cost_foundation.sql` | Cost foundation (Phase 1, Task 1.2) — `pos_products.avg_cost_mm`, `sale_items.unit_cost_mm`, `stock_movements.unit_cost_mm`, `stock_operations.source_kind`/`source_id`; server-authoritative average cost, sale snapshot and movement stamp |
| `20270114000000_cost_visibility.sql` | Cost visibility (Phase 1 follow-up F1) — `bought_price_minor_units` is a cost field: product creation/update and the sync base force it to 0 (or keep it) for an actor without `cost_profit` |
| `20270115000000_reporting_pnl.sql` | F4 core reporting (Task 2.1) — `pos_cost_tracking` (one row, stamped when the migration ran), `pos_cost_value_minor`, the named revenue source `pos_report_sale_revenue_lines` (header discount split by largest remainder) and `pos_report_stock_loss_totals`, plus `pos_report_profit_summary`, `pos_report_profit_by_day`, `pos_report_item_profit`, `pos_report_inventory_value` and `pos_report_stock_losses` — each requiring `reports` AND `cost_profit` |

| `20270116000000_collect_later.sql` | Collect later (Phase 4, F1) — `sales.collect_later`, append-only `sale_pickups` (PICKUP/CANCEL ledger, tenant-scoped composite keys, `sale_pickup` sync payload key), take-now PICKUP rows via `pos_create_sale`'s `p_initial_pickups`, and the SECURITY DEFINER RPCs `pos_list_waiting_pickups`, `pos_record_pickup`, `pos_cancel_pickup_remainder` (shared `pos_pickup_cancel_core`), `pos_swap_collect_later`, `pos_pickup_history`; D-LOAN balances, D-VOID refund/stock netting, D-REPORT revenue lines, and drawer functions that net CASH pickup refunds |

| `20270117000000_review_fixes.sql` | Phase 4B review fixes — exact `picklist_items.pickup_milliunits`/`pickup_store_id`, pickup send-to-warehouse and tick RPCs, `pos_customers.customer_no` trigger/backfill, and name/id inventory keyset paging. |
| `20270118000000_bulk_orders.sql` | Bulk orders (Phase 5, F2) — **UNAPPLIED** (not yet applied to production; apply to staging first): `bulk_orders`, `bulk_order_lines`, append-only `bulk_order_takes` / `bulk_order_payments`, RLS, grants, triggers and the SECURITY DEFINER RPCs `pos_bulk_order_save_core`, `pos_bulk_order_check`, `pos_bulk_order_uncheck`, `pos_bulk_order_release`, `pos_bulk_order_unrelease`, `pos_bulk_order_take_core`, `pos_bulk_order_pay_core`, `pos_bulk_order_cancel_lines`, `pos_list_bulk_orders`, `pos_get_bulk_order`, `pos_report_bulk_orders`. |
| `20270119000000_shop_profile.sql` | Shop profile (Phase 6, F3 printing) — **UNAPPLIED** (not yet applied to production; apply to staging first): `shop_profile` table, RLS, grants, `pos_get_shop_profile` / `pos_save_shop_profile`, and `pos_sync_apply_inventory_base` with the priority-2 OWNER-only `shop_profile` branch. |
| `20270120000000_round3.sql` | Round 3 data (schema v50) — **UNAPPLIED**: workers' price, paid step, cash-movement void columns, sale-edit columns and the `sale_revisions` / `sale_payment_changes` ledgers; register and bulk release-guard functions. |
| `20270121000000_round4.sql` | Round 4 — **UNAPPLIED and DESTRUCTIVE to money-tracking data**: removes finance (E2), adds picklist-take/picklist profit and reporting functions, purchase edit core (G1), workers' pay ledger and `pos_pay_workers` (H1), register/shift updates (H2), bulk-order customer list and price list (I1), Paid-step-only bulk flow (I2) and readable audit text (J1). **APPLYING THIS FILE DELETES ALL MONEY-TRACKING DATA ON THE SERVER IT RUNS ON.** |

All migrations `20270113` through `20270121` are **UNAPPLIED** to
production: apply them to staging first, verify there, and apply to
production only after explicit owner approval and a fresh
`supabase migration list --linked` reconciliation. The latest active
migration is `20270121000000_round4.sql`.

## Deployment and ordering safeguards

The complete 35-file chain was cold-replayed on 2026-12-09 against an empty
PostgreSQL 17 scratch database: all 35 migrations applied in filename order,
followed by the POS inventory integrity suite, the direct-purchase E2E suite,
and the multi-unit factor regression suite (23 assertions). Earlier partial
replays (14-file, 21-file chains) are historical evidence only.

**Cold replay is NOT production reconciliation.** A cold replay proves the
files compose on an empty database; it says nothing about which versions a
real project has already recorded. Verified remote history (2026-12-09,
`supabase migration list --linked` on the linked production project): the
remote `supabase_migrations.schema_migrations` contains ONLY the ten archived
versions (`20261031000000`…`20261111000000`); the baseline `20261030000000`
and every forward migration are unrecorded remotely. Before ANY deployment,
re-run `supabase migration list --linked` and reconcile per
`docs/architecture/migration-history-repair.md` — never execute the baseline
against a populated database.

Do not rename or reorder a migration that may already have been applied. New
migrations must sort after `20261231000000` unless a reviewed
migration-history repair explicitly establishes a safe alternative. All
migrations are forward-only and must not be applied to production without
explicit owner authorization.

The historical one-off scripts that used to live under `docs/*.sql` were
removed on 2026-12-13; they were never part of the migration chain and must
not be restored from git history onto a populated customer database.

## Archived migrations

The ten incremental migrations (`20261031…`–`20261111…`) that were applied
to production BEFORE the baseline export used to sit in
`backend/supabase/migrations_archive/`. Their effects are inside the baseline
snapshot, so they were removed from the tree on 2026-12-13. `migration repair`
only needs their version numbers (listed in
`docs/architecture/migration-history-repair.md`); to read one, use
`git show e96873c:backend/supabase/migrations_archive/<file>`.

## Cold replay

A brand-new database is built by applying this directory from empty:

```bash
# Local Docker Postgres 17 (creates roles/extensions schema the export
# assumes, then applies every active migration in order):
docker run --rm -d --name pos-pg -e POSTGRES_PASSWORD=postgres -p 55432:5432 postgres:17
bash backend/supabase/scripts/replay_migrations.sh
```

The script ends with object/signature assertions, including the current
13-argument `pos_create_sale` signature — update it whenever a migration
legitimately changes an asserted signature.

CI runs the same replay plus object/security assertions — see
`.github/workflows/ci.yml` (`supabase-replay` job).

### 20270120000000_round3.sql

Adds schema v50: `workers_price_minor_units` on `pos_products`; `paid_step_at`
and `paid_step_by` on `bulk_orders`; cash-movement void columns; `edited_at`
and `edit_count` on `sales`; and the `sale_revisions` /
`sale_payment_changes` ledgers.

Privileged functions: `pos_bulk_order_mark_paid_step`,
`pos_cash_movement_void_request`, `pos_cash_movement_void_approve`,
`pos_cash_movement_void_reject`, `pos_sale_edit_apply_core`,
`pos_register_day` and `pos_register_days`. The release guard trigger
`pos_round3_bulk_release_guard` refuses Release before Check + Paid. All new
functions revoke EXECUTE from `anon` and `authenticated` and grant only
`service_role`/`postgres`.

### 20270121000000_round4.sql

Round 4 server changes (schema v51, local engine):

- E2 removes money tracking completely: finance tables (`finance_entries`,
  `finance_categories`, `pos_finance_*`), finance functions, finance columns,
  finance sync branches and finance permissions. **APPLYING THIS MIGRATION
  DELETES ALL MONEY-TRACKING DATA ON THE SERVER IT RUNS ON.**
- A7 `pos_take_picklist_pickup_item` writes `sale_pickups`; A10 profit
  reports; A11 sales totals/revenue trend; B2 `pos_credit_customer_balances`.
- G1 purchase edit core (`purchase_revisions`, edit columns,
  `pos_purchase_edit_core`).
- H1 workers' pay ledger (`workers_pay_entries`), purchase/workers ledger
  writes and `pos_pay_workers`; H2 register/shift support and `purpose`
  cash movements.
- I1 `bulk_customers` / `bulk_customer_prices`, `pos_bulk_line_price`, the
  bulk-list rule and the forced cashier price. I2 drops
  `pos_bulk_order_check` / `pos_bulk_order_uncheck`; `mark_paid_step` stamps
  `checked_at` and line cost. J1 readable audit text in server functions.

All new functions revoke EXECUTE from `anon` and `authenticated` and grant
only `service_role`/`postgres`.

### 20270122000000_round5.sql

Round 5 server changes (schema v52, local engine). Not applied anywhere yet;
staging first.

- A4 `pos_purchase_edit_core`: an edit checks only its own stock change and
  never lets stock go below zero.
- A14 `pos_sales_totals`, `pos_revenue_trend`, `pos_product_summary`: sales and
  fakturs in one total, each counted once; workers' price is never revenue.
- B1 seeds Berari (`pos_customers.id = 'walk-in'`) for every tenant.
- C3 `faktur_cities` and `bulk_customers.city_id`.
- C4 `bulk_order_takes` allows `LATER` and a null `stock_operation_id`;
  `pos_bulk_order_reserve_core`, `pos_bulk_order_reserved`,
  `pos_bulk_order_reserve_web`, `pos_bulk_order_line_taken`,
  `pos_bulk_order_take_core`.
- C5 `pos_bulk_order_save_core`, `pos_bulk_order_cancel_lines`: stock leaves on
  create, and an edit or cancel moves the difference.
- C6 `pos_bulk_order_release` no longer needs payment; the trigger
  `pos_round3_bulk_release_guard` is dropped.
- C7 `bulk_order_payments.group_id`, `pos_bulk_order_pay_core`,
  `pos_faktur_pay` (oldest faktur first), `pos_bulk_order_json`.
- SYNC `pos_sync_apply_inventory_base` with every Round 5 branch.
- C10 `pos_credit_customer_balances` without faktur debt.
- Edited sales: `pos_sale_edit_apply_core` moves stock for added and dropped
  products too, keeps every line's own unit and identity, and refuses to edit
  away goods already handed over; `pos_void_edit_stock` (new) and the two void
  base functions put exactly the edited quantities back.
- `pos_purchase_edit_core` also moves the average cost for a price-only edit,
  in the app's cost scale (it was 1000 times too small), and accepts an edit
  in a smaller unit.
- `pos_create_sale` adds up take-now rows of one line; `pos_bulk_line_price`
  uses a smaller unit's configured price.

Tests: `backend/supabase/tests/round5_test.sql`.

### 20270123000000_round6.sql

Round 6 server changes (schema v53, local engine). Not applied anywhere yet;
staging first.

- Columns: `pos_products.discount_price_minor_units`; `bulk_orders` front
  balance, discount, archived and rest moved; `direct_purchases` void columns
  and status `VOIDED`.
- Seeds Home/Giveaway (`pos_customers.id = 'giveaway'`) for every tenant, new
  ones by trigger.
- Fakturs: `pos_bulk_order_save_core`, `pos_bulk_line_price` (discount price),
  `pos_faktur_pay` and `pos_bulk_order_pay_core` (one faktur per payment, cash
  from sync goes to the shop's open shift), `pos_bulk_order_cancel_lines`
  (refund in the same transaction), `pos_bulk_order_archive`,
  `pos_bulk_order_set_rest_moved`, `pos_bulk_order_take_core`,
  `pos_bulk_order_totals`, `pos_bulk_order_json`, `pos_report_bulk_orders`.
  Dropped: `pos_bulk_order_pay`, `pos_bulk_order_mark_paid_step` and the old
  signatures of the replaced functions.
- ቀሪ እቃ: `pos_list_waiting_pickups`, `pos_cancel_pickup_remainder`,
  `pos_pickup_cancel_core`, `pos_swap_collect_later`.
- Purchase void: `pos_purchase_void_check`, `pos_purchase_void_request`,
  `pos_purchase_void_core`, `pos_purchase_void_decide`; `pos_purchase_edit_core`
  refuses a voided or waiting purchase; `pos_last_purchase_cost_mm` skips voided
  ones.
- Reports: `pos_sales_totals`, `pos_revenue_trend`, `pos_product_summary`,
  `pos_cashier_performance`, `pos_report_profit_summary` ("Given away"),
  `pos_report_sale_revenue_lines` (cancelled goods leave the quantity too).
- Register: `pos_register_drawer_at`, `pos_register_day`, `pos_register_days` no
  longer count an edited sale's cash change twice.
- Log text: `pos_format_br`, `pos_faktur_sentence`, `pos_faktur_payment_log`,
  `pos_faktur_state_log`.
- SYNC `pos_sync_apply_inventory_base` with every Round 6 branch;
  `pos_sale_edit_apply_core` accepts text snapshots.

Tests: `backend/supabase/tests/round6_test.sql`. It also replays
`round6_day.json` and `round6_week.json`, written by the app's own tests
(`UPDATE_ROUND6_DAY=1`, `UPDATE_ROUND6_WEEK=1`), and compares the server's
numbers with the tablet's.

### 20270124000000_salesman.sql

Salesman server side (schema v54, local engine). Not applied anywhere yet;
staging first, after `20270123000000_round6.sql`.

- Six `salesman_*` tables with row level security and no access for browser
  roles, like every other tenant table.
- `pos_salesman_book` and `pos_salesman_to_give` (reads; the bought price only
  for an owner), `pos_salesman_write` (every web action) and the sync branches
  that apply a tablet's rows for the actor of its stored grant.
- One truth on every device (`docs/CLOUD_SYNC.md`): the triggers `send_again`,
  `touch_received_at` and `settle_short_fakturs`, the faktur merge, cash voids,
  waiting goods and store deletes from a device that was offline.

Tests: `backend/supabase/tests/salesman_test.sql`, `two_devices/run.sh`; `round6_week.json` also
carries a week of Salesman work from the tablet.
