# Cloud Sync Architecture (Phase 11 foundation)

This document explains **what was built, why it was built this way, and why
nothing else was built yet**. It is written for a reviewer auditing the move
from a single offline Windows till toward a future multi-device / cloud-viewed
system.

## 1. The problem the roadmap set out to solve

The app is today a **single-device, offline-first** POS: one Windows PC, one
SQLite file, no network. The stated goal is to grow toward:

* the owner viewing sales/reports remotely (a phone or browser), and
* eventually more than one register selling at once.

Those two goals are **not the same engineering problem**, and conflating them
is the main risk in the original roadmap. Remote *viewing* is a
**single-writer** problem: one till writes, the cloud only receives and displays.
There are no concurrent edits to merge. True multi-device *selling* is a
**multi-writer** problem and is the only case that needs conflict resolution.
The original outbox work built the single-writer foundation. The POS inventory
increment now adds explicit multi-device stock deduction, idempotent movements,
and persisted offline-stock conflicts; it still does not attempt general CRDT
merging or warehouse integration.

## 2. What was built (the safe, reversible core)

A **transactional outbox**. SQLite remains the single source of truth. Every
business write now also appends one row to a new local `sync_outbox` table,
**inside the same database transaction**, recording "this entity changed and
still needs pushing."

```text
SaleRepository.saveSale()  ──►  BEGIN TRANSACTION
   validate eligible store/product │
   conditional stock deduction     │
   append stock_movement           │
   insert sales + sale_items       │
append sync_outbox row  ◄───────┘   all-or-nothing
                              COMMIT
```

Files added (`frontend/lib/core/sync/`):

| File | Responsibility |
| ------ | ---------------- |
| `sync_outbox_entry.dart` | The queued-change model + the `SyncEntities` / `SyncOperations` vocabulary shared with any future backend. |
| `sync_outbox.dart` | `upsert()` / `delete()` helpers that write an outbox row through a `DatabaseExecutor` so they can run **inside** the caller's transaction. |
| `sync_outbox_repository.dart` | `pending(limit)`, `pendingCount()`, `markSynced(ids)`, `pruneSynced()` — read/compaction API for the queue. |
| `sync_backend.dart` | `abstract class SyncBackend` + `NoopSyncBackend` (a backend that is "not configured" and pushes nothing). |
| `sync_service.dart` | `syncNow()` drains the queue to the backend; on any failure the rows **stay queued**. |

Wired into: `SaleRepository` (`saveSale`, `voidSale`, `requestVoid`,
`approveVoidRequest`, `rejectVoidRequest`) and `ShiftRepository` (`openShift`,
`addCashMovement`, `closeShift`).

**Properties this buys us, and why they are audit-relevant:**

* **Offline-first, guaranteed.** There is no network call on the write path. If
  there is no internet, selling is completely unaffected — the queue just grows.
* **Atomic.** Because the outbox row is in the same transaction as the sale, you
  can never have a sale that forgot to record itself for sync, or a sync record
  for a sale that rolled back.
* **Durable.** Queue rows live in the SQLite file, so they survive app crashes
  and restarts. Nothing is lost between sessions.
* **Idempotent replay.** The server applies sales by `entity_id` and inventory by
  deterministic sale-line movement identity, so a retry after a dropped
  connection cannot double-count a sale or a stock deduction.
* **Pluggable, and provably inert today.** The app ships with
  `NoopSyncBackend` (`isConfigured = false`), so `syncNow()` is a no-op. The
  feature cannot alter production data until someone deliberately supplies a
  real backend. This is the "reversible" property: the whole increment is dark
  until switched on.

## 3. Schema change (v8 → v9)

One additive table and one index; **no existing table or column was touched**,
so the migration is a pure `CREATE TABLE IF NOT EXISTS`:

```sql
CREATE TABLE sync_outbox (
  id TEXT PRIMARY KEY, entity_type TEXT NOT NULL, entity_id TEXT NOT NULL,
  operation TEXT NOT NULL, payload TEXT NOT NULL,
  created_at TEXT NOT NULL, synced_at TEXT
);
CREATE INDEX sync_outbox_pending ON sync_outbox(synced_at);
```

The pre-existing `sales.synced_at` and `devices.last_sync_at` columns already
gave us sync-readiness; v9 adds the queue. The v8→v9 upgrade path is covered by
an automated migration test that rewinds a database and reopens it.

`sync_outbox` is deliberately **not** included in the JSON backup/export, and
`counters` are deliberately **not** mirrored to the cloud: a receipt counter
must never cross a network boundary or two devices would race the same numbers.

## 4. Persistent sign-in (opt-in, default OFF)

Added `frontend/lib/core/auth/session_store.dart`: a `SessionStore` abstraction with
a settings-table implementation, an opaque random token bound to
`userId + issuedAt + expiresAt`, a 12-hour lifetime, and `UserRepository.getById`
that refuses to rehydrate a deactivated account.

* The "Stay signed in on this PC" switch in **Settings → Account** is **off by
  default**. This is a deliberate anti-regression: auto-resuming an OWNER
  session on a shared till would break the per-person accountability that shift
  tracking and void approvals depend on. It only turns on when the operator
  chooses it, and turning it off clears any stored session.
* A restored login is still checked against the live `users` table, so a
  deactivation or delete revokes the persisted session immediately.

**Deliberate deviation from the roadmap:** the roadmap specified
`flutter_secure_storage` for this. We did **not** add it, for two reasons an
auditor should weigh:

1. It is a native Windows plugin. Adding it now puts the offline, reproducible
   release build at risk for a capability that has nothing to secure yet —
   **there is no server and therefore no real access/refresh token**. Storing a
   made-up token in the OS vault would be security theater.
2. The `SessionStore` is an **interface**. When the cloud backend lands and
   issues genuine short-lived access + refresh tokens, swapping the settings
   table for `flutter_secure_storage` is a one-class change with no callers
   touched. We took the seam, not the dependency.

The token currently holds **no secret material** — never the password or the
PBKDF2 hash — so storing it in the local settings table leaks nothing that
helps an attacker recover credentials.

## 5. What was deliberately NOT built yet (and why)

These require accounts/keys/infrastructure only the owner can provision, and
each is a hard-to-reverse or externally-visible action. Building them blind
would create risk, not value:

* **A real `SyncBackend` + Supabase/Postgres deployment** — needs a provisioned
  project and credentials. The server schema now lives in `backend/supabase/migrations/`,
  so this is a "connect", not a "design", when the account exists.
* **General conflict resolution / CRDTs / row versioning** — still out of scope.
  POS inventory implements the narrower guarantee it needs: a stale offline
  deduction is preserved as an explicit inventory conflict instead of merging
  arbitrary business rows or allowing negative stock.
* **Push notifications (FCM)** — needs Google/Firebase project setup; purely an
  add-on once there is a backend to notify from.
* **Web dashboard / mobile clients / expanded RBAC** — downstream of the data
  actually reaching the cloud. The owner confirmed OWNER + CASHIER is sufficient
  for now, so no role model was expanded.

## 6. How to turn this on later (the intended next step)

1. Provision Postgres (or Supabase), apply `backend/supabase/migrations/`.
2. Implement `SyncBackend` against it (`isConfigured` true once credentials are
   present; `push()` performs the idempotent upserts).
3. Inject that backend into `SyncService` and call `syncNow()` from a timer /
   app-resume / post-sale hook. **No changes to `SaleRepository` /
   `ShiftRepository` are needed** — the enqueue is already wired.
4. Replace `SettingsSessionStore` with a `flutter_secure_storage` implementation
   and real server-issued tokens.

## 7. Test coverage for this phase

* `test/core/sync/sync_outbox_test.dart` — enqueue on every wired write; Noop
  leaves the queue; a recording backend pushes and marks synced; a throwing
  backend leaves rows queued; `pruneSynced` removes only synced rows.
* `test/core/database/migration_test.dart` — v8→v9 adds `sync_outbox` +
  `sync_outbox_pending`, starts empty, and preserves existing sales.
* `test/core/auth/session_store_test.dart` — save/load round-trip, expiry,
  tampered-record rejection, and `getById` refusing inactive/unknown accounts.
* `test/core/sync/supabase_sync_backend_test.dart` — request mapping to the right
  tables, the `merge-duplicates` + server `User-Agent` headers, throw-on-non-2xx
  (so rows stay queued), and sale-delete cascading to its items — all against a
  mock HTTP client, no real network.

## 8. Supabase backend — now implemented (and how it is secured)

`frontend/lib/core/sync/supabase_sync_backend.dart` implements `SyncBackend` over the
Supabase PostgREST API. This turns the previously-inert seam into a working push
path. Points an auditor should note:

* **Idempotent upserts.** Each queued entity is POSTed with
  `Prefer: resolution=merge-duplicates` and `?on_conflict=id`, so a retry after a
  dropped connection overwrites by primary key and can never double-count a sale.
  On any non-2xx the backend throws; `SyncService` leaves the rows queued and the
  next drain retries.
* **Credentials never leave the PC.** Only the four transactional entities are
  pushed (sale+items, shift, cash movement, void request). Users, devices and
  products are NOT synced. The cloud mirror is therefore **foreign-key-free**
  (originally `docs/supabase_schema.sql`, now part of the migration baseline) — no password hashes or account rows are stored in
  the cloud, and a sale lands even though the cloud has no cashier/device rows.
* **Secret-key handling.** The project URL and key are supplied at build time via
  `--dart-define=SUPABASE_URL/SUPABASE_KEY`, so they are **not committed to the
  repository**. When they are absent the app builds as the offline-only release
  (`NoopSyncBackend`). This key is a **service/secret** key that bypasses row-level
  security, so this build is for the **owner's own shop PCs only** and must not be
  distributed to customers; the long-term design is per-device auth tokens once the
  backend issues them.
* **Supabase "browser" block.** Supabase rejects its `sb_secret_…` keys with a 401
  when a request looks like it originates from a browser. The backend therefore
  sends a server-style `User-Agent: WholesalePOS-Sync/1.0`. Verified live: a
  POST → read-back → DELETE round-trip succeeded against the real project.
* **Timezones (resolved).** SQLite writes timestamps as local time without an
  offset. Every outbox payload is converted to UTC at enqueue
  (`SyncOutbox.payloadTimestampsToUtc`, BIZ-05), and the pull converts back to
  the device's wall clock. Synced sales and cash movements keep the till's
  business time when it is at most 90 days old; an older date (a reset clock)
  becomes the time the row arrived and a later one at most cloud time + 10
  minutes (`pos_clamp_business_time`, `20270124000000_salesman.sql`, BIZ-01).
  The device that made the row takes the corrected time back on its next pull,
  so a sale is on the same day everywhere.
* **Wrong device date.** `ClockWatch` (`frontend/lib/core/sync/`) compares the
  device's clock with the `Date` of every cloud answer and keeps the newest one
  in `settings.cloud_time_seen`. More than an hour off, or earlier than that
  kept time while offline, shows a red line on every page. Selling goes on.

### 8a. Mobile sync — safe default and the private-use opt-in (SUPERSEDED by §8b)

> **Phase 18 note:** the whole embed-the-secret question below is obsolete for
> phone and buyer builds — the license-gated sync gateway (§8b) now takes
> precedence over this path automatically whenever the licensing function URL
> is baked in. Kept for the developer's own desktop secret path and history.

A phone build inherits the same `SUPABASE_URL` / `SUPABASE_KEY` defines, but
the APK is a distributable artifact: anyone who has the file can unpack it and
extract the key. That is why `SupabaseSyncBackend.fromEnvironment()` adds one
extra rule for Android:

* **Safe default (`NoopSyncBackend`)** — on mobile, if the URL and key are
  baked in but the operator has *not* explicitly opted in, the app refuses
  the credentials, prints a one-shot startup notice explaining why, and
  behaves exactly like the offline release. A `flutter build apk --release`
  with the licensing define but no sync flag therefore produces a **shippable
  APK that cannot leak the key** — sync is simply off on the phone.
* **Private-use opt-in** — for the shop's own handful of phones on the owner's
  own network (never distributed, never posted to a store), pass:

  ```powershell
  flutter build apk --release `
    --dart-define=WHOLESALE_POS_LICENSE_PUBLIC_KEY=<hex> `
    --dart-define=SUPABASE_URL=<project-url> `
    --dart-define=SUPABASE_KEY=<secret-key> `
    --dart-define=WHOLESALE_POS_UNSAFE_EMBED_SYNC_SECRET=true
  ```

  The name of the flag is intentional: `UNSAFE_EMBED` makes it awkward to
  add by accident and easy to grep in CI logs. When this flag is set the
  phone behaves like a shop PC — sync runs, mirror tables fill.

  Trade-offs the owner accepts by flipping it: the secret is inside the APK
  on disk and in memory; anyone with the APK (or the phone) can extract it;
  RLS cannot help because the key bypasses RLS by design. So the key must
  match a Supabase project whose only entry point is this shop, and the
  owner should rotate the key from the Supabase dashboard if a phone or APK
  is ever lost. If the app is going to be distributed beyond the shop or
  listed on an app store, **do not use this flag** — wait for the
  anon-key + row-level-security backend (see §9).

* **Unit-testable** — the branching lives in `SupabaseSyncBackend.selectBackend(
  url, key, unsafeAllowEmbed, isMobile)`, a pure function covered by
  `test/core/sync/backend_selection_test.dart`. The tests assert all four
  combinations (empty key → Noop, desktop → live regardless of flag, phone
  without flag → Noop, phone with flag → live) so an accidental change to
  the rule fails CI rather than ships.

### 8b. Phase 18 — the license-gated sync gateway (multi-tenant, sellable)

The Phase-12 problem: sync authenticated with the project **secret key**, which
bypasses RLS entirely, so it could only ever live inside the owner's own locked
desktop builds — never in a distributable. The Phase-18 replacement reuses the
trust primitive the licensing system already mints: the **signed v2 license**
(Ed25519, device-bound, contains `customer_id`).

```text
client (no keys)                    sync Edge Function (service role)
  outbox batch ───────────────────►  1. verify Ed25519 signature + expiry
  { action:'push',                   2. license row not revoked server-side
    license:<signed payload>,        3. (code,fingerprint) holds an ACTIVE seat
    entries:[…] }                    4. upsert rows, STAMPING customer_id from
                                       the license — caller cannot address
                                       another shop's partition
```

* **Server** (`supabase/functions/sync/index.ts`, deployed, JWT-verify off like
  `licensing`): mirrors `push` / `pull` / `ping`. Authenticates with the license
  itself — the anon key is never sent and has `REVOKE ALL` plus RLS-with-no-
  policies on every mirror table, so direct PostgREST access is dead even with
  a valid-looking request. `customer_id` is taken ONLY from the verified
  license payload, never from client JSON. Seat deactivation cuts sync on the
  next drain (registration check per request).
* **Schema** (originally `docs/supabase_sync_multi_tenant.sql`; now in the migration baseline): every
  mirror table gained `customer_id uuid NOT NULL REFERENCES customers(id)`,
  PK became `(customer_id, id)` (local uuids are namespaced per shop), and
  read indexes lead with `customer_id`. One Supabase project now hosts many
  shops without cross-reads possible at any layer below the function.
* **Client** (`pos_cloud_engine/lib/src/sync/sync_gateway_backend.dart`): implements the same
  `SyncBackend` seam. Reads the license lazily per drain from the
  `license_code` setting — activate mid-session and the next 30-second tick
  starts flowing, no restart. Un-activated devices throw before any HTTP call,
  so `SyncService` keeps rows queued and selling is unaffected.
* **Selection priority** (pure + tested in
  `test/core/sync/sync_gateway_backend_test.dart`, 13 cases): desktop with
  baked secret → legacy direct path (unchanged, owner PCs only). Otherwise
  gateway whenever its URL resolves (explicit
  `WHOLESALE_POS_SYNC_FN_URL` define, or derived by swapping the licensing
  URL's `/licensing` suffix for `/sync` — so `tools/build_release.ps1`
  enables it with zero extra flags). Otherwise the legacy mobile opt-in.
  Otherwise Noop. **A phone build with the release script's defines can no
  longer sync through the secret path even if the UNSAFE flag is passed —
  the gateway preempts it.**
* **Verified live 2026-10-24**: real license minted by the licensing function
  → `ping` ok; push in client vocabulary (`sale`/`UPSERT`) → 2 rows landed
  stamped with the right `customer_id`; `DELETE` cascaded sale_items;
  forged license rejected 401; `has_table_privilege('anon',…)` false on every
  mirror table.

## 9. What still remains before the phone/dashboard view

The write path and POS stock movement feed are implemented. General dashboard
clients and broader reference-data workflows remain future work. Multi-register
inventory selling is supported only for stores explicitly classified for direct
POS deduction; warehouse-connected stores and warehouse synchronization remain
out of scope.

## 10. Multi-device rules (two or more tills on one shop)

A second device turns every "the local row is the truth" shortcut into a silent
divergence, because nothing crashes — the other device simply keeps a different
opinion. The rules below are the ones that had to be made explicit; each is
enforced in code and covered by a test.

### Server

* **An UPDATE must move the row forward** (originally `docs/supabase_sync_delta.sql`; now in the migration baseline).
  The pull is a keyset walk over `(received_at, id)`, and `received_at` was a
  `DEFAULT now()` — stamped on INSERT and never again. A void, a decided void
  request or a closed drawer changed the row in place and kept its original
  stamp, so it never re-entered the feed: till B kept counting voided money,
  kept showing decided requests as pending, and could not open a drawer at all
  (one OPEN shift per shop). A `BEFORE UPDATE` trigger now stamps it on every
  mirror table, so *no* writer can forget. Moving later in the ordering is also
  safe for the walk: the worst case is a second delivery, and re-applying a
  known row is a no-op.
* **Pull paging keys per table.** Every pulled table pages by
  `(received_at, <key columns>)`. `product_images` (PK
  `customer_id, product_id, image_id`) and `stocktake_lines` (PK
  `customer_id, operation_id, product_id`) have no `id` column, so they
  order by their key columns and emit `next_cursor` as
  `{received_at, k:{…}}`; every other table keeps `{received_at, id}` and
  `stock_movements` keeps `{seq}`. Clients treat the cursor as an opaque
  JSON object. A multi-key table sent an old-shape `{received_at, id}`
  cursor restarts at that `received_at` with `>=` semantics — duplicates
  are safe because appliers upsert. Cursor values are interpolated into
  the PostgREST `or()` filter only through `pgrstQuote` (double-quote and
  backslash escaping) after validation as strings of 1–200 chars with no
  control characters, so server-minted ids like
  `inventory-conflict:…`, `reconcile:…` and `si-sync-<uuid>-<uuid>` page
  correctly without opening injection.
* **Device ≠ user (Request 3 actor grants).** The signed license proves the
  DEVICE, never which person is at the till, so `pos_sync_apply` no longer
  trusts actor ids inside pushed payloads (`cashier_id`, `user_id`,
  `created_by`, `requested_by`). After a password sign-in the native client
  calls pos-api's public `issue_actor_grant` action — which re-verifies the
  password AND the signed license — and receives an opaque token bound to
  (tenant, user, device). The sync gateway stores only its SHA-256 digest in
  `sync_mirror.actor_grant_hash`; `pos_sync_apply` resolves the digest to a
  live user and uses THAT user for every actor column, then enforces the
  user's feature permissions (`pos`/`register`/`finance`/`warehouse`) through
  permission-wrapped RPCs. A missing/expired/revoked grant leaves the row
  PENDING (`ACTOR_AUTH_REQUIRED`) and the client reports it `deferred` — the
  outbox entry stays queued, nothing is discarded or falsely acked. The
  primary grant is always the entry's OWN actor: when the payload names an
  actor whose grant is absent, the row defers rather than borrowing the
  signed-in user's grant (Request 3 final corrections). Owner
  accounts are never mutable through device sync: devices may provision
  CASHIER accounts under an owner grant, but cannot create/promote owners or
  change any existing credential — those go through live pos-api only.
  Grants expire, are bound to the issuing device fingerprint, and die on a
  `token_version` bump (password/status change) or explicit revocation.
  Offline tills keep selling; authorization is proven at push time, and a
  row that cannot yet be verified simply waits in the outbox.
* **Explicit sync outcomes and durable quarantine** (Request 3 acceptance).
  Every staged row resolves to `APPLIED`, `DEFERRED` (actor grant or
  prerequisite missing — stays PENDING), `RETRYABLE` (transient
  infrastructure failure — deadlock, serialization, connection loss — stays
  PENDING with a `RETRYABLE:` marker and is never a verdict on the record),
  or `REJECTED` (permanent validation/authorization refusal). The client
  acks ONLY `applied`; deferred/retryable/stored rows stay queued. A
  rejected row moves to a durable quarantine on the device (original
  payload, entity identity, server error, timestamps — schema v24) that is
  never auto-retried and never pruned; the operator reviews it under
  Settings → Cloud Sync → Rejected sync records with deliberate retry or
  confirmed discard. Retry is a real server-side recovery, not a local
  requeue: the client calls the sync gateway's `recover` action, which runs
  `pos_sync_recover` — it re-queues ONLY rows still marked `REJECTED` back to
  `PENDING` (never `APPLIED`, never an already-`PENDING` row), writes a
  `SYNC_RECOVERY` audit entry preserving the previous refusal, then re-runs
  `pos_sync_apply` so grants, permissions and payloads are genuinely
  re-validated. The apply RPCs' own idempotency (sale/movement ids, the
  one-deposit/one-reversal-per-collection guards) means recovery cannot
  duplicate an already-applied financial transaction. A record the gateway
  refused before staging reports `missing` and stays quarantined; a backend
  without recovery support tells the operator so honestly instead of
  pretending the requeue did anything. Unchecked `*_unchecked` money RPCs
  are not executable by `service_role` — only the permission-checked
  wrappers are.
* **Upload queue health** (SYNC-05/06/07). The till sends pending rows in
  batches of at most 200 entries and 4 MB serialized, all in one cycle; an
  HTTP 413 halves the batch and retries, and a single entry that still does
  not fit (or is over 8 MB) is quarantined with reason "too large". The
  gateway answers `ok: true` with per-entry results whenever the request was
  valid (`ok: false` is kept for request-level errors), and the client always
  honours per-entry results: applied rows are acked, rejected rows
  quarantined, failed/stored/retryable rows stay queued. A deferred row is
  backed off on the device (`sync_outbox.next_attempt_at`, schema v43:
  min(2^attempts, 60) minutes) so deferred rows no longer hold the front of
  the queue; the Settings sync tile shows "N waiting: reason". Gateway HTTP
  calls time out (push and pull 60 s, recover 30 s) and a timeout is an
  ordinary retryable failure.
* **Refused stock operations** (INV-04). When the server rejects a
  `stock_operation` (transfer, adjustment, stocktake) and the entry is
  quarantined, its local `PENDING` stock movements are marked `REJECTED` and
  on-hand is re-projected, so the till no longer shows stock the cloud never
  accepted. A retry, or a late `applied` answer, puts them back to
  `PENDING`. The refusal is visible in the quarantine list; no server-side
  conflict row is written.
* **Device business time** (BIZ-01). A sale or cash movement replayed through
  sync keeps the time it happened on the till: `pos_sync_apply` restamps
  `created_at` from the payload, kept when it is within the last 90 days
  (`pos_clamp_business_time`, see "Timezones" in §8). Duplicates are
  never restamped.
* **Per-actor finance attribution** (Request 3 acceptance).
  `sync_mirror.actor_grant_hashes` carries one grant digest per actor the
  payload names (`created_by`, `completed_by`, `deleted_by`), so a finance
  entry created by cashier A and completed by cashier B lands with
  `created_by = A`, `completed_by = B`, and the cash deposit attributed to
  the completer through the locked `pos_complete_finance` RPC. Payload actor
  ids only SELECT which staged grant to resolve — the resolved user is what
  is recorded, so a forged id cannot re-attribute the entry. The final
  `DELETED` status is not treated as the whole history: `pos_sync_apply`
  replays each independently authorized transition in order — insert PENDING
  under the creator, `pos_complete_finance` under the completer (its own
  audit row and cash deposit), `pos_delete_finance_entry` under the deleter
  (its own audit row and reversal) — so a create+complete+delete that all
  happened offline before first sync keeps every actor, and CASH
  collections get exactly one deposit and one reversal because the device's
  cash legs carry `source_finance_entry_id` and the server-side reversal
  skips legs the device already posted. Since migration
  `20261204000000_request3_financial_integrity` the dedup is atomic: a unique
  index on `(customer_id, source_finance_entry_id, type)` lets one DEPOSIT and
  one WITHDRAWAL exist per collection, and `pos_add_cash_movement` /
  `pos_complete_finance` / `pos_delete_finance_entry` all insert with
  `ON CONFLICT DO NOTHING`, so two devices racing different movement ids for
  the same leg converge on one row — the loser is handed the existing
  movement, never a financial failure.
* **Legacy unlinked reversals** (Request 3 financial integrity, hardened by
  `20261205000000_request3_legacy_reversal_safety`). Tills that queued a cash
  reversal before `source_finance_entry_id` existed send a WITHDRAWAL with
  no collection link. The server never matches on amount alone, and exact
  reason text is not proof of uniqueness either. A legacy leg is adopted
  only when ALL of these hold: the EXACT generated reason
  (`Reversal: deleted cash collection from <category> (<source>)`), the
  amount, AND actor evidence (movement user equals the entry's
  `deleted_by`/`completed_by` or the delete-time actor — a missing
  `deleted_by` no longer bypasses actor checking) point at exactly ONE
  collection, AND the bidirectional check proves that movement could not
  belong to any OTHER collection (strong and weak candidate counts both
  equal one). Adoption is atomic (`UPDATE ... RETURNING`); a movement
  claimed by a concurrent delete is re-read and candidates recomputed —
  processing order never assigns the leg.
  Everything less stays unresolved: two or more matching movements, one
  movement matching multiple collections, a category rename that broke the
  stored reason, a reason/source mismatch, or insufficient actor evidence
  all leave the staged `finance_entry` PENDING with a durable
  `LEGACY_REVERSAL_AMBIGUOUS` marker — the payload and every movement are
  preserved, nothing is acknowledged, and NO server reversal is written
  while a plausible old reversal (same amount, reversal-shaped reason)
  might already exist. A genuinely absent reversal still produces exactly
  one server-written leg.
  **Late arrivals** (`20261206000000_request3_late_reversal_dedup`). An
  old-format unlinked withdrawal can reach the cloud AFTER the collection's
  reversal already exists — server-written, or device-written and adopted
  at delete time — in a later batch or after the entry reached DELETED.
  Before inserting an unlinked legacy withdrawal, the insert path checks
  the recorded linked reversals: same reason text + amount + actor
  evidence. Exactly one strong AND one weak candidate means it is the same
  money already in the drawer — the existing movement id is returned as
  `duplicate: true` and nothing new is written. Conflicting or ambiguous
  evidence raises `LEGACY_REVERSAL_AMBIGUOUS`, which `pos_sync_apply`
  defers as PENDING with the durable marker — the push is never
  acknowledged and the payload stays in `sync_mirror` for review.
  **Operator resolution:** there is no dedicated UI — resolution is a
  deliberate database action via audited functions (never bare UPDATEs).
  Two cases:
  * The movement DOES belong to the collection: call
    `SELECT pos_link_legacy_reversal('<tenant>', '<movement>',
    '<entry>', '<operator>', '<note>');`. It validates the unlinked
    WITHDRAWAL and the COMPLETED CASH collection, refuses a conflicting
    existing leg, links atomically, and writes a `LEGACY_REVERSAL_LINKED`
    audit row with the operator identity, both ids, timestamp and note.
    An identical retry is a safe no-op. Then re-run sync apply — the
    deferred entry converges. NOTE: `<operator>` is a SQL parameter —
    operator-ATTESTED identity recorded for accountability, not
    independently authenticated.
  * The movement does NOT belong to that collection (e.g. an unrelated
    same-amount reversal from another till): record an explicit, audited
    verdict — `SELECT pos_mark_movement_unrelated('<tenant>',
    '<movement>', '<entry>', '<operator>', '<note>');`. This writes a
    `cash_movement_reconciliations` row (`resolution = 'UNRELATED'`,
    operator, timestamp, note) plus a `LEGACY_REVERSAL_MARKED_UNRELATED`
    audit entry. The movement itself is NEVER modified or deleted. The
    verdict is scoped to the (movement, collection) pair: it unblocks only
    that collection's delete, which then writes its own server reversal.
    To reverse a mistaken verdict call
    `SELECT pos_revoke_unrelated_verdict('<tenant>', '<movement>',
    '<entry>', '<operator>', '<note>');` — it removes the verdict row AND
    writes a `LEGACY_REVERSAL_UNRELATED_REVOKED` audit entry; the original
    `MARKED_UNRELATED` audit event is preserved, never erased.
  Devices with older pending outbox records do NOT need a special upgrade
  step for the common case — uniquely attributable records reconcile
  automatically on the next push, and late duplicates converge on the
  existing linked reversal — but records that land in the ambiguous
  states above wait for one of the two manual resolutions rather than
  being silently reconciled.
* **First-owner bootstrap** (Request 3 acceptance). A native install creates
  its OWNER offline and reconciles through pos-api's `setup_owner` (activation
  code + one-owner policy + rate limits), passing the local user id and its
  cloud-format credential so local and cloud identities match.
  `pos_setup_owner` is idempotent for the same id and serializes concurrent
  attempts per tenant; a different existing owner yields a conflict, never a
  silent overwrite. A same-id retry is idempotent ONLY when the submitted
  username and credential (`pw_salt` + `pw_hash`) match the stored owner row
  exactly. Pass-the-hash is closed (Request 3 final corrections): the
  pre-hashed credential is a replayable verifier, not proof of the plaintext
  password, so pre-hashed creation and pre-hashed same-id retry return a
  SESSION-LESS success (`ok` + `user_id`, `created`/`reconciled`) and never
  mint an OWNER JWT — `OwnerBootstrapService` marks reconciliation done on
  that response without needing a token. Only the plaintext-password path
  (web bootstrap, password verified server-side) issues a session; normal
  OWNER login always goes through the real password verification flow.
* **Privileged transitions are never applied from pushed payloads** (Stage
  4.1 / audit H1). A license proves the device, never WHICH USER acted, so
  the gateway stages and applies only data: `pos_create_sale` hardcodes
  `COMPLETED` and `pos_sync_apply` inserts void requests as `PENDING`. A
  pushed `VOIDED`/`APPROVED`/`REJECTED` payload can no longer mint an
  authoritative transition. Owner-authorized voids recorded offline are
  kept in the local `pending_owner_actions` store and released through
  `pos-api`'s JWT-authenticated `void_sale`/`approve_void`/`reject_void`
  actions, where `p_user` is carved from the verified token — see
  `frontend/lib/core/sync/owner_action_reconciler.dart`.
* **Cloud-side void invariants** (`backend/supabase/migrations/
  20261125000000`–`20261127000000`). A `BEFORE INSERT` trigger on
  `void_requests` takes `SELECT ... FOR UPDATE` on the sale row, which
  serializes request insertion against `pos_void_sale`/`pos_approve_void`:
  insert-first commits PENDING and the void's settle trigger approves it;
  void-first makes the insert fail. An `AFTER UPDATE` trigger on `sales`
  settles still-PENDING requests in the same transaction, attributed to
  `voided_by` — and only when it is non-NULL, so no unattributed approval
  can be manufactured. A composite FK `(customer_id, sale_id)` →
  `sales(customer_id, id)` rejects requests for missing or cross-tenant
  sales, and a partial unique index allows at most one PENDING request
  per sale.

### Client (`lib/core/sync/sync_pull_applier.dart`)

* **A pulled row is never dropped for a missing foreign key.** `sales` requires
  `cashier_id`, `shift_id` and `device_id`, and the till that made a sale may
  be the only one that has seen the cashier or the drawer. A dropped insert
  loses the sale, its line items and its movements silently. The applier now
  mints the missing parent first — an inactive, soft-deleted placeholder user
  that cannot sign in and is hidden from the staff list, a closed zero-cash
  drawer, an "Unknown register" device — and then keeps the sale.
* **Only one-way transitions are applied.** A stale `COMPLETED` page can no
  longer un-void a sale; a void request only moves PENDING → decided; a shift
  only moves OPEN → CLOSED. A change still queued in this till's own outbox is
  left alone; everywhere else the server's row wins, whatever its date (since
  2026-12-25, see "One truth on every device").
* **Cloud-owned account fields are adopted.** Role, `is_active`, `deleted_at`
  and `permissions` follow the cloud, so a cashier switched off (or a role
  changed) in the browser stops signing in on every till. A local password is
  never overwritten — the browser credential is stored beside it (schema 15).
* **Parents are pulled before their children.** The puller applies one table at
  a time in dependency order and stops the run as soon as a table was not
  exhausted, instead of pulling `sale_items` while `sales` still has a backlog
  and refusing every orphan.
* **The pull walk covers the credit tables.** `pos_customers` is pulled
  immediately before `sales` (a pulled loan sale finds its customer),
  `sale_payments` immediately after `sale_items`, `sale_pickups`
  immediately after `sale_payments`, the four `bulk_order*` tables
  immediately after `sale_pickups` (orders/lines follow the server,
  takes/payments append), and `credit_repayments`
  immediately after `cash_movements`.
* **A child row whose parent has not landed stops the page — it is never
  skipped past the cursor.** When `sale_items`, `sale_payments`,
  `credit_repayments`, `product_images`, `stocktake_lines`,
  `picklist_items`, `direct_purchase_lines`, `void_requests`,
  `bulk_order_takes`, `bulk_order_payments` or a
  `stock_movements` operation leg meets a missing parent, the applier
  commits the rows before it and reports the stop index; the puller saves
  the cursor of the LAST APPLIED row (never the page cursor) and retries
  the table next cycle. If the same orphan blocks a table for 20
  consecutive pulls it is skipped once — logged, with the counter kept in
  `settings` under `sync_orphan_strikes.<table>` — so a genuinely broken
  row cannot stall sync forever.

## 11. POS inventory stock integrity

Inventory-linked sales use `sale_items.stock_store_id` to retain the cashier's
original store selection. Manual lines keep `productId = 'MANUAL'` and a null
store; historical real-product rows with no store remain inventory-free.

### Local transaction and movement identity

`SqfliteSaleRepository` validates the live store, its explicit
`pos_direct_deduction` flag, the product association, positive whole milliunit
quantity, and available balance inside the sale transaction. A conditional
`UPDATE ... WHERE on_hand_milliunits >= quantity` prevents concurrent local
oversell. Sale rows, line snapshots, stock, audit, outbox, and the movement commit
or roll back together. Manual lines never touch inventory.

**Pack units (v37 columns, v38 semantics):** a product's units form a
biggest → smallest chain — `products.unit` is the biggest (and the unit
prices are quoted per), each `pack_units_json` entry is the next-smaller
unit with a factor counting how many fit inside the unit above, and every
stored quantity is counted in the smallest unit. A sale line may bill in
any unit of the chain. `sale_items.unit_factor_milliunits` snapshots how
many smallest-unit milliunits 1000 billed milliunits contain at sale time;
every deduction path — local `baseMilliunitsFor`, server
`pos_apply_stock_movement`, and the sync restore — converts
`billing_quantity_milliunits × factor` (round half up) before touching
stock, so `quantity_milliunits` in `stock_movements` is always smallest
units. Voids restore the stored deduction quantity verbatim, and
`quantity_text` keeps the unit the cashier actually sold ("2 Carton").
Products carry their unit chain as `pack_units_json` (each entry may hold an
optional `price_minor_units` sell price for that unit); the sync product
upsert only overwrites it when the payload contains the key, so an older
client's edit cannot wipe packs.

**Average cost (v45 local / migration 20270113 server).** `products.avg_cost_mm`
is the moving weighted-average cost per smallest stock unit, maintained
inside every stock-affecting write — purchase receipts and direct purchases
blend their line cost in, void/return stock comes back at the line's
`sale_items.unit_cost_mm` snapshot, and every other movement kind stamps the
current average on `stock_movements.unit_cost_mm` without changing it. The
server is the authority: client product payloads never carry `avg_cost_mm`,
the sync pull applies the server value even when the product row loses its
`updated_at` race, and `pos_update_product_unit_chain`/`pos_rescale_milliunits`
rescale the average inversely so a unit-size change keeps stock value
identical. `sale_items.unit_cost_mm` rides the normal sale pull; devices keep
the device-supplied snapshot for offline sales and web sales fill it from
`products.avg_cost_mm`. Cost fields are also a permission surface: the
`cost_profit` feature tick (owner always passes) gates them — pos-api strips
`avg_cost_mm`/`unit_cost_mm` from product, sale-item, movement and inventory
responses for actors without it, and the item-detail screen shows the cost
rows only through the same `canSeeCosts` check.

**Changing unit sizes on a stocked product (owner decision 2026-12-13,
20270110, replaces the MU-02 lock).** The count in the BIGGEST unit is kept:
when the biggest unit's total size changes (12 → 24 Piece per Carton), every
store balance and reorder threshold is rescaled by new/old, half up (60 Piece
= 5 Carton becomes 120 Piece = 5 Carton). The rescale is a posted
`ADJUSTMENT` stock operation per store, so the ledger adds up. Native tills
post it locally in the product-update transaction
(`SqfliteProductRepository.update`) and push it with the product; the
server's sync product branch no longer refuses the chain change. The web
path (`update_product`) calls `pos_update_product_unit_chain`, which does the
same in one server transaction. A relabel, or a reshuffle that keeps the
biggest unit's total, moves nothing. An open (DRAFT) stocktake listing the
product must be finished or cancelled first. Limit: adjustments are deltas
computed from the changing device's balance, so a sale another till has not
synced yet is rescaled at the old size when it lands.

Each inventory line has stable movement ids:

```text
stock:<sale_item_id>:deduct
stock:<sale_item_id>:restore
```

SQLite and PostgreSQL enforce one movement per sale line and kind. The movement
stores the original store, product, quantity, sale, and line identity. The balance
stays only in `store_inventory`; the ledger is the audit/replay record, not a
second mutable balance. A v28 backup carries both balance and movement identity,
so restore/device re-registration cannot replay a deduction.

### Cloud application and offline conflicts

The licensed sync gateway applies sales through inventory-aware PostgreSQL
wrappers. `pos_apply_stock_movement` locks the relevant rows, validates tenant,
store, product, and actor permissions, and changes stock plus movement sequence in
one transaction. Sync takes the same tenant advisory lock as direct sales and voids
before touching store/stock rows, preventing lock-order deadlocks. If a validated
store classification and its first inventory sale arrive in one batch, the sale is
deferred after the classification lands and applied once on the next pass; a store
that remains ineligible is still rejected. Legacy direct PostgREST sale sync fails
closed for inventory lines; those operations require the gateway.

When cloud stock is insufficient during offline synchronization, the sale is
preserved, the movement is recorded as `REJECTED`, and an
`inventory_sync_conflicts` row retains the reason and durable movement id. The
sync result is `deferred`, not `applied`, so the outbox entry is not acknowledged.
`pos_create_sale` reports `CONFLICT` or `UNRECONCILED`, and pos-api returns HTTP
409 with the sale id and conflict ids. Only an owner can list or record a
resolution. Resolution does not invent stock or relabel a rejected movement as
applied; physical/financial reconciliation remains an explicit operator process.

The pull feed sends only `APPLIED` movements, ordered by `cloud_seq`. Clients
page with a `{seq}` cursor, attach cloud sequence to an existing local movement
without applying its delta twice, and refuse snapshots that would overwrite a
newer movement-adjusted balance or an unsynchronized local movement.

### Stock operations (schema v31 / migration 20261219)

Non-sale stock work — adjustments, store-to-store transfers and physical
stocktakes — syncs as one `stock_operation` entity per operation. The outbox
payload is an aggregate: `stock_operation` (header), `stocktake_lines` (count
snapshots) and `stock_movements` (the immutable legs the operation produced,
ids `{operation_id}:mv:{seq}`). `stock_operation` is a mutable entity because a
stocktake moves `DRAFT -> POSTED`/`CANCELLED`; `POSTED` and `CANCELLED` are
terminal on both device and server, so a stale replay can never regress or
re-open an operation.

`pos_apply_stock_operation` applies the aggregate atomically inside the
per-row `pos_sync_apply` block: header upsert with immutable-identity check,
count lines insert-or-ignore, then for `POSTED` operations each movement is
inserted with a fresh `cloud_seq` under the same `pos_stock_movement_sequence`
advisory lock `pos_apply_stock_movement` uses, and `store_inventory` is updated
in the same transaction. Deterministic movement ids make delivery and replay
idempotent; a negative resulting balance or an identity mismatch rejects the
whole entity — nothing partially applies.

Dependency deferral mirrors the sale path: the branch keeps the mirror row
`PENDING` while a referenced store, stock row or product has not landed, and
applies it on a later pass. `TRANSFER_IN` is exempt from the stock-row check —
the helper creates the destination `store_inventory` row itself (inheriting the
source reorder threshold), exactly as the local repository does, so every
device converges on the same row.

Pull ordering is `stock_operations`, `stocktake_lines`, then `stock_movements`.
Operation movements carry `operation_id`, nullable sale refs and the same
`cloud_seq` watermark discipline as sale movements; a device that originated
the operation reconciles its own `PENDING` rows to `APPLIED` instead of
double-counting, and `TRANSFER_IN` to an unstocked pair creates the local stock
row the same way the cloud did. `stock_operations`/`stocktake_lines` are pulled
as ordinary tenant-scoped tables; downloaded rows never enqueue outbound
writes.

### Void restoration

Owner-authorized direct and approved voids call the same idempotent restoration
helper in the sale transaction. Restoration follows the original applied
deduction's store, product, and quantity even if the sale line's current store
snapshot is later changed or cleared. Manual and historical null-store lines are
no-ops. A missing original deduction records a conflict instead of manufacturing
stock.

### Store and warehouse boundary

`stores.pos_direct_deduction` is an explicit fail-closed classification. Existing
and new stores default to false; only an inventory-authorized actor may enable
it. Names, ids, balances, and stock levels are never treated as store type. The
future warehouse-connected store must remain ineligible until its separately
scoped workflow exists. No receiving, dispatch, reservation, transfer,
replenishment, or warehouse synchronization is implemented here.

## Summary for the auditor

The team converted a single-writer offline POS into a sync-ready system with a
transactional, durable outbox and then added the narrower multi-device guarantee
required for POS stock: atomic local deduction, deterministic movement replay,
concurrency-safe cloud application, explicit offline conflicts, and original-store
void restoration. General CRDT merging, warehouse integration, deployment, and
production migration remain deliberately out of scope.

## Rate Limiting — Best Effort Only

Login attempts are rate-limited by an in-memory counter inside the
`pos-api` Edge Function (see `loginThrottle` in `index.ts`). This is
best-effort by design:

* **Does not span isolates.** If Supabase scales the function to N
  containers, each container has its own counter. Effective rate limit
  is N × the configured maximum.
* **Resets on container recycle.** A cold start zeroes the counter.
* **Not durable.** No database, no Redis — only the process's memory.

The mitigation layered on top is PBKDF2-HMAC-SHA256 at 210,000
iterations per attempt (~50ms of CPU on modest hardware). A brute-force
attacker is slowed but not stopped.

**Current posture is acceptable** for a single-tenant shop with a small
isolate pool. If the tenant is targeted by sustained credential
stuffing, deploy a durable rate limiter (Redis, or a Postgres-based
counter with TTL). This is a real decision for scale, not a bug.

## Procurement (schema v32 / migration 20261220000000)

* Entities: `supplier`, `purchase_order`, `purchase_receipt` outbox types;
  suppliers and orders are mutable (newest-wins), receipts are staged
  mutable but server-idempotent.
* Pull order: `suppliers` → `purchase_orders` → `purchase_order_lines` →
  `purchase_receipts` → `purchase_receipt_lines`, all before
  `stock_movements`; the receipt's `PURCHASE_RECEIPT` operation header
  arrives via the `stock_operations` feed.
* `pos_apply_purchase_receipt` is the sole server path for a receipt's
  stock effect: it locks the PO row (serializing concurrent receipts),
  validates lines against server-persisted `ordered/received` quantities,
  inserts receipt + lines, delegates stock posting to
  `pos_apply_stock_operation` (single authoritative balance path), then
  recomputes received projections and PO status — all atomic.
* Idempotency: receipt id + full line content must match or the apply
  raises `PURCHASE_RECEIPT_IDENTITY_CONFLICT`; deterministic movement ids
  (`rcpt-<receiptId>:mv:<seq>`) and existing-row checks make replay a
  no-op. The order-row `FOR UPDATE` lock makes two receipts competing for
  the last outstanding units serialize — the loser rejects.
* `received_milliunits` is never trusted from the client; the server
  recomputes it from inserted receipt lines. PO status derives from live
  projections: any outstanding → PARTIALLY_RECEIVED, none → FULLY_RECEIVED.
* Archived suppliers block new POs locally but never block receiving
  against an already-ordered PO.
* Pull: receipts/lines are insert-or-ignore (immutable); PO status never
  regresses below local progress except to CANCELLED; received quantities
  take MAX(local, cloud) so own pending receipts are not regressed — the
  stock effect itself arrives once via the cloud_seq movement watermark.
* Draft line restatement (migration 20270112): a draft push carries the
  order's whole line set, and the apply drops the server's draft lines the
  push no longer lists before upserting, so a re-edited synced draft no
  longer fails on the one-line-per-product key. Devices keep a product's
  line id when a draft is restated, and the pull applier replaces an
  unreceived local line that a pulled line for the same product supersedes.
  Known limit: pull carries no deletes, so a line removed from a draft on
  one device can stay on another device that already pulled the draft (and
  come back if that device pushes the draft). Edit a draft order on one
  device at a time.
* Web (pos-api, 2026-12-13): suppliers and purchase orders are written by
  the `pos_web_*` functions, receipts and direct purchases by the same apply
  functions sync uses, so the browser and the app share the rules and the
  ledger writer.

## Direct purchases (schema v33 / migration 20261222000000)

* Entities: `direct_purchase` outbox type; staged IMMUTABLE — absent from
  both `MUTABLE_ENTITIES` (edge function) and `SyncEntities.mutable`
  (contract mirror). A posted purchase is a ledger row, so a duplicate
  push never replaces the staged payload, and a deferred purchase
  awaiting its store/products keeps its original request (the
  PENDING-row grant refresh still applies). `direct_purchase_lines` are
  carried inside the same payload (`payloadKeys`), so the header, its
  lines, and the stock legs travel as one staged aggregate.
* Pull order: `direct_purchases` → `direct_purchase_lines`, both in the
  inventory pull group before `stock_movements`; the purchase's
  `PURCHASE_RECEIPT` operation header (`dp-<purchaseId>`) and movement
  legs arrive via the `stock_operations` feed like any other posting.
* `pos_apply_direct_purchase` is the sole server apply path: it
  validates the payment method (`CASH`/`BANK`/`LOAN`), `POSTED` status,
  actor and store references, and every line (positive milliunits,
  non-negative minor-unit cost, non-empty name/unit snapshots, existing
  product) BEFORE writing anything — all inside the apply transaction.
* Idempotency: same purchase id + identical content returns quietly;
  same id + different content raises an identity conflict. Deterministic
  movement ids (`dp-<purchaseId>:mv:<seq>`) make replay a no-op, and the
  stock effect delegates to `pos_apply_stock_operation` — the single
  authoritative balance path shared with sales and receipts.
* Attribution: the stored `purchased_by` and the stock-operation actor
  are the verified grant actor resolved by `pos_resolve_actor_grant`,
  never the payload's `purchased_by` — a same-tenant id in the payload
  cannot re-attribute the purchase, and a deferred row whose grant was
  refreshed by a later pusher still converges instead of rejecting.
* Defer-on-missing-deps: if the store or any line's product has not
  landed yet, the mirror row stays `PENDING` with `DEFERRED:` apply
  error rather than failing permanently.
* Local side: `SqfliteDirectPurchaseRepository.createPurchase` writes the
  header, lines, POSTED `stock_operations` row, movements, balance
  deltas, audit and the sole `direct_purchase` outbox entry in one
  transaction; caller-supplied `purchaseId` makes confirm retries
  idempotent. `sync_pull_applier` applies pulled purchases
  insert-or-ignore with line snapshots preserved.

## Product categories (schema v34 / migration 20261223000000)

* Entity: `product_category` outbox type; staged MUTABLE (in both
  `MUTABLE_ENTITIES` and `SyncEntities.mutable`). Categories can be
  created, renamed, archived/unarchived; newest-wins on conflict.
* Pull order: `product_categories` before `products` and `product_images`
  so products can reference the category id they carry.
* Server apply: inserts/updates are idempotent upserts on the composite
  `(customer_id, id)` PK; `archived` soft-delete is a normal column update.
  Categories are reference data — they never carry a balance effect and do
  not interact with `stock_movements` or `store_inventory`.
* Local side: categories live in the `product_categories` table; `products`
  carries a nullable `category` TEXT FK to `product_categories.id`. The
  importer restores `product_categories` before `products` so the FK
  resolves.

## Multi-image product support (schema v34 / migration 20261223000000)

* Entity: `product_image` outbox type; staged MUTABLE (in both
  `MUTABLE_ENTITIES` and `SyncEntities.mutable`). A product can have up
  to 5 images, each with a stable `image_id`, `sort_order` (0 = hero),
  compressed JPEG bytes, and timestamps.
* Cloud schema: `product_images` table has composite PK
  `(customer_id, product_id, image_id)` with `onConflict:
  "customer_id,product_id,image_id"`. The hero image's `image_id` is
  mirrored onto `products.image_id` so the catalogue row references its
  primary photo without a join.
* Pull order: `product_images` after `products` and `product_categories`
  (the puller pages one table at a time in dependency order; see §12
  Client).
* Local side: `product_images` rebuilt to composite PK `(product_id,
  image_id)` with legacy rows backfilled `image_id = 'primary'`,
  `sort_order = 0`. Fresh installs create the same composite-PK table
  directly via `_createProductImagesTable`. The hero image
  (`sort_order = 0`) mirrors `image_id` onto `products.image_id`.
* Backup/restore: `product_images` exports composite-PK rows with
  `image_id` and `sort_order`; restores write the same shape.
  Pre-v34 backups restore an empty `product_images` table.

## Mixed sale payments (schema v35 / migration 20261227000000)

* The sale outbox payload gains a `payments` array beside `sale`/`items`:
  `{id, sale_id, method, amount_minor_units, created_at}` per tender
  (`CASH`/`BANK`/`LOAN`). The header `payment_method` is derived from the
  split (`deriveSalePaymentMethod`): nothing collected → `LOAN`, one
  tender → `CASH`/`BANK`, otherwise `MIXED`.
* Server: `sale_payments` mirrors `sale_items`' tenancy shape — composite
  PK `(customer_id, id)`, FK `(customer_id, sale_id)` → `sales`, method
  CHECK, positive amount, `received_at` trigger. `pos_create_sale` gains a
  12th argument `p_payments`: it validates the split sums to the
  recomputed total with distinct methods and a matching derived header,
  then inserts the rows in the same transaction as the sale.
* Pull: `sale_payments` is a pull table applied insert-or-ignore like
  `sale_items`; pre-v35 sales have no rows and every reader falls back to
  the header method, so old data keeps reporting correctly.
* Reporting/drawer: revenue trend, dashboard stats, product summary,
  cashier performance and the shift drawer math sum tenders from
  `sale_payments` with the same header fallback — a `MIXED` sale's cash
  feeds the drawer, its loan does not.
* pos-api `insert_sale` validates each payment's shape and forwards
  `p_payments`; `MIXED` is an accepted header method.
* Backup/restore: `data_exporter`/`data_importer` carry `sale_payments`;
  pre-v35 backups restore an empty table and rely on the header fallback.

## Customer credit / receivables (schema v36 / migration 20261228000000)

* New entities: `pos_customer` (MUTABLE — renames, phone/notes edits and
  soft-deletes are newest-wins) and `credit_repayment` (append-only
  ledger, not in `SyncEntities.mutable`). Payload keys are `customer` and
  `repayment`.
* `sales.customer_id` locally is the POS credit customer; server-side it
  maps to `sales.credit_customer_id` — the existing `sales.customer_id`
  stays the tenant key and is never taken from the payload.
* Server schema: `pos_customers` (composite PK `(customer_id, id)`,
  tenant-scoped, soft-delete) and `credit_repayments` (composite PK
  `(customer_id, id)`, composite FK to `pos_customers`, CHECK that
  cash+bank > 0, `received_at` trigger).
* `pos_credit_customer_balances(p_customer)` derives every balance:
  `SUM(LOAN sale_payments on COMPLETED sales) − SUM(repayments)`, joined
  per `pos_customer_id`. `pos_record_credit_repayment` validates the
  customer exists and is not deleted, the split is positive, and the
  amount does not exceed the outstanding balance — all inside the apply
  transaction; replays are idempotent no-ops.
* `pos_create_sale` gains a 13th argument `p_credit_customer_id`
  (defaulted): when present it stamps `sales.credit_customer_id`, which
  is what puts the loan portion on the customer's account.
* pos-api credit actions (`list_credit_customers`, `save_credit_customer`,
  `delete_credit_customer`) are gated on the `pos` feature — the same tick as
  the POS sales that use the customer directory. The removed credit-tracking
  actions (`list_credit_customer_credits`, `credit_customer_balance`,
  `list_credit_repayments`, `record_credit_repayment`) are no longer exposed.
  `insert_sale` forwards `sale.customer_id` as `p_credit_customer_id`.
* Pull order: `pos_customers` before `sales`, `credit_repayments` after
  `cash_movements`; the applier stops the page at a repayment whose
  customer has not landed yet (retried next cycle, skipped only after 20
  blocked pulls) and resolves `shift_id`/`created_by` through the same
  ensure-parent helpers sales use.
* Local side: `SqfliteCreditRepository` derives balances with the same
  rule (sale_payments LOAN tender with header fallback for pre-v35 rows,
  minus repayments), validates repayments transactionally, and stages
  `pos_customer`/`credit_repayment` outbox entries — repayments are
  ledger-owned so a training account's collections never sync.

### Phase 3 hardening (migration 20270102000000 / 20270103000000)

* **A stale customer push cannot undo a newer edit.** The `pos_customer`
  branch applies only when the incoming `updated_at` is strictly newer than
  the stored one (a tie keeps the stored row), and requires the resolved
  actor to hold `pos`.
* **Removing a customer is an owner act; an open faktur blocks it.** Both
  the pos-api action (`OWNER_ONLY`) and the sync branch refuse a tombstone
  from a non-owner or while the customer still has a faktur that is not
  archived and not cancelled. A loan never blocks deletion. The fixed
  customers `walk-in` (Berari) and `giveaway` (Home/Giveaway) can never be
  deleted or renamed, and an older device's name for them is ignored.
* **A MIXED sale needs its allocations.** `pos_create_sale` refuses a MIXED
  header with no `sale_payments` rows and a LOAN part with no live credit
  customer.
* **A collection records the resolved actor.** The `credit_repayment` branch
  writes `created_by` from the verified actor, never from the payload claim.
  A cash leg is re-homed onto the server's open shift (`pos_ensure_shift`);
  a bank-only collection needs no shift.
* **A void refunds what a customer over-paid (migration 20270109, owner
  decision 2026-12-13; replaces the earlier refusal).** When the debt that
  survives a void is smaller than what was already collected,
  `pos_void_sale` / `pos_approve_void` write a refund: a `credit_repayments`
  row `refund:<sale id>` with a negative cash amount on the actor's open
  shift, so the balance returns to zero and expected cash drops by what was
  paid out. pos-api answers `409 REFUND_REQUIRED` (with
  `refund_minor_units`) until the caller sends `refund_confirmed: true`; the
  till asks the owner twice before recording the void and its
  owner-action replay sends the confirmation. The till writes the same
  `refund:` row locally (not queued) and the pull overwrites its amount
  with the cloud's. The `credit_repayment` branch refuses any negative or
  `refund:` row pushed by a device, and the `void_request` branch no longer
  refuses requests on part-repaid sales.
* **A voided sale leaves nothing in the warehouse.** Open sale picklists are
  tombstoned (PK-02); a COMPLETED one stays as history. The void itself puts
  the stock back. The `Return: <customer>` list that 20270109 added is gone
  since 20270124 (client, 2026-12-25), which also takes away the ones still
  waiting.
* **A sale's warehouse list follows the sale (20270124).** Goods cannot be
  taken off the list of a normal sale (the stock would be lost): the app opens
  "Void sale" or "Return items" instead, and both sides refuse the direct
  delete. After an edit or a return the open list shrinks, grows or goes, and
  added goods get a list of their own (`_fitWarehouseListToSale` on the
  device, `fitPicklistsToSale` in pos-api). A person with only `pos` may push
  the lists of the sales they edited themselves
  (`pos_edited_the_sale_of_list`), no other list.
* **Collections are drawer money.** `pos_expected_cash`,
  `pos_shift_summary`, `pos_shift_counters` and `pos_close_shift_unchecked`
  add the cash leg to expected cash and report `credit_cash` / `credit_bank`
  separately — the same arithmetic `SqfliteShiftRepository` has always used,
  so a browser and a till closing the same shift agree.
* **Practice money settles nothing.** `pos_is_demo` excludes a training
  account's collections from the drawer *and* from
  `pos_credit_customer_balances`, mirroring `notDemoOperator` natively.

### Phase 4 — collect later (migration 20270116000000_collect_later)

* **`sale_pickups` is an append-only mirror table.** `PICKUP` rows record
  what a collect-later customer took (at sale time for the take-now part,
  later from the Pickups screen or an auto-picklist tick); `CANCEL` rows
  record an owner cancellation with the refund that actually left
  (`refund_minor_units`/`refund_method`, `LOAN` meaning debt credited, not
  cash paid) and `note = 'SWAP:<new receipt>'` on swap cancellations. Rows
  are never updated or deleted on either side — local triggers abort both,
  and the sync branch only inserts.
* **The payload key is `sale_pickup`.** Devices enqueue the entity under
  `SyncEntities.salePickup` → payload key `sale_pickup`; `pos_sync_apply`
  reads that key (the table is `sale_pickups`). Initial take-now pickups
  written by `pos_create_sale` reuse the client's row id, so a sale push
  and its `sale_pickup` push converge on one row instead of doubling it.
* **Pickup/cancel/swap run as `SECURITY DEFINER` RPCs, not PostgREST
  writes.** `pos_record_pickup`, `pos_cancel_pickup_remainder`,
  `pos_swap_collect_later` and `pos_list_waiting_pickups` do the whole
  operation in one transaction with integer/NUMERIC math mirroring
  `CollectLaterMath` and the Task 2.1 discount allocation. The tenant comes
  from the verified caller (pos-api passes it after JWT verification),
  EXECUTE is revoked from PUBLIC/anon/authenticated, `pickups` feature is
  checked inside record/list, and cancel requires `pickups` while swap
  additionally requires OWNER.
  pos-api's pickup actions are thin RPC wrappers — no money math in JS.
* **Quantities are smallest-unit milliunits everywhere.** The API contract,
  `sale_pickups.quantity_milliunits`, `pos_list_waiting_pickups` output and
  `CollectLaterMath` all speak the line's smallest unit; billed→smallest
  conversion happens once via `unit_factor_milliunits`.
* **D-LOAN:** a `CANCEL` with `refund_method = 'LOAN'` reduces the
  customer's debt — `pos_credit_customer_balances` nets
  `LOAN tenders − LOAN cancels − repayments` over non-voided sales. No
  `credit_repayments` row is written for a pickup cancellation.
* **D-VOID/D-REPORT:** voiding a collect-later sale restores
  `ordered − Σ CANCEL` per line at the line's `unit_cost_mm`, refunds
  `paid(CASH/BANK) − Σ CASH/BANK cancel refunds`, and drops LOAN tenders
  and LOAN cancels out of the debt automatically (non-voided only).
  `pos_report_sale_revenue_lines` nets each sale's revenue by its CANCEL
  `refund_minor_units` and its cost by cancelled qty × `unit_cost_mm` on
  the SALE day, identical to the local reporting repository.
* **Drawer functions net pickup refunds.** `pos_expected_cash`,
  `pos_shift_summary`, `pos_shift_counters` and
  `pos_close_shift_unchecked` subtract CASH-method CANCEL refunds, matching
  `SqfliteShiftRepository`'s register math.
* **Auto-picklist fulfilment records pickups.** `picklist_items.sale_item_id`
  links an auto-generated picklist line to its sale line; ticking it taken
  appends a `PICKUP` for the line's waiting quantity in the same local
  transaction (and queues a `sale_pickup` outbox row). Manual lists carry
  no link and are unchanged.

### Phase 4B review fixes (migration 20270117000000_review_fixes)

* **Exact pickup lines carry `pickup_milliunits` and `pickup_store_id`.**
  A collect-later auto-picklist line keeps the exact smallest-unit quantity
  and the chosen warehouse store; ticking it taken records that exact
  `PICKUP` instead of rounding to `requested_qty`, and the source store (the
  warehouse) may differ from the sale line's `stock_store_id` (the counter).
* **Send to warehouse and warehouse tick are atomic RPCs.**
  `pos_send_pickup_to_warehouse` creates a PENDING picklist for a free
  waiting quantity at a store with `auto_picklist` + `pos_direct_deduction`;
  `pos_toggle_picklist_pickup_item` writes the `PICKUP`, posts a `TRANSFER`
  stock operation (with `TRANSFER_OUT`/`TRANSFER_IN` movements) when the
  warehouse store differs from the sale store, and completes the list.
  `pos_record_pickup` and `pos_list_waiting_pickups` subtract the
  at-warehouse quantity from the free waiting quantity and report
  `at_warehouse_milliunits` on each line.
* **Customer numbers are server-assigned per tenant.** `pos_customers.customer_no`
  is filled by the `pos_customers_assign_no` BEFORE INSERT trigger using
  `MAX(customer_no) + 1` under a per-tenant advisory lock; incoming client
  numbers are ignored. A BEFORE UPDATE guard keeps `OLD.customer_no`, so no
  payload can set or change it. Existing rows were
  backfilled by `created_at, id`, and the unique index covers
  `(customer_id, customer_no)`. Deleted
  customers keep their number, so a number is never reused. A duplicate phone
  is a non-blocking warning containing the existing customer's number/name.
* **Inventory paging is name-first.** `pos_list_inventory_page` orders by
  `lower(name)` then `id` with a matching hex-encoded keyset cursor so the
  native and web product lists show the same order.


### Phase 5 — bulk orders (migration 20270118000000_bulk_orders)

* **Four mirror tables, two ledgers.** `bulk_orders` (mutable header with
  owner check/release/cancel stamps and a server-assigned `order_no`) and
  `bulk_order_lines` (price/qty snapshots, soft-deleted draft lines) upsert
  newest-wins; `bulk_order_takes` (`TAKE`/`RETURN`) and
  `bulk_order_payments` (`PAYMENT`/`REFUND`, split into items/workers parts)
  are append-only — local triggers abort update/delete and the sync branch
  only inserts, exactly like `sale_pickups`.
* **Payload keys are `bulk_order`, `bulk_order_take`, `bulk_order_payment`.**
  `bulk_order` is a MUTABLE entity (the whole order aggregate rides one
  outbox row); takes and payments enqueue their own rows inside the same
  local transaction as the stock operation / drawer write.
* **Takes post stock through the shared posting path.** A `TAKE` writes a
  `BULK_ORDER_TAKE` stock operation and a `RETURN` a cost-bearing
  `BULK_ORDER_RETURN`; `pos_apply_stock_operation` treats the return kind
  as cost-bearing so average cost is restored. Pulled takes never move
  local stock — the movements arrive through `stock_movements` like every
  other operation.
* **Lifecycle and money are owner-gated twice.** pos-api's seven
  check/uncheck/release/unrelease/untake/pay/cancel-lines actions are
  OWNER_ONLY in `authorization.ts`, and the SQL `pos_bulk_order_*`
  functions re-check `pos_is_owner` inside the transaction. Feature ticks
  `bulk_orders` (entry/edit) and `bulk_orders_take` (tick released rows)
  gate `save_bulk_order`, `take_bulk_order_line`, `list_bulk_orders`,
  `get_bulk_order` and `bulk_orders_report` (`reports`).
* **Derived balances, never stored.** Items/workers paid and balances come
  from `BulkOrderMath` over the payment ledger; the customer's receivable
  balance adds the unpaid items part via `pos_credit_customer_balances`,
  shift drawer math nets CASH payments/refunds, and revenue reporting
  counts checked orders — all mirrored identically in SQL and Dart.
* **Pull order:** the four tables land with the sale children — after
  `sale_pickups`, before `stock_movements` — so a pulled take's
  `stock_operation_id` resolves. Takes/payments whose order, line or
  author has not landed stop the page at the cursor like other orphans.

### Phase 6 — printing shop profile (migration 20270119000000_shop_profile)

* **One table, one mutable payload.** `shop_profile` (single row `id = 'shop'`
  per tenant) carries the optional printed-document header: `name`, `phone`,
  `address`, `tin`, `footer_note`, `logo_base64` (resized PNG), `updated_at`,
  `updated_by`.
* **Readable by any signed-in user, writable by the owner only.** The table
  has RLS allowing tenant reads; `pos_save_shop_profile` and the
  `pos_sync_apply_inventory_base` branch reject non-owner writes
  (`OWNER_AUTH_REQUIRED`), and pos-api keeps `save_shop_profile` in
  `OWNER_ONLY` while `get_shop_profile` has an empty feature list (any
  signed-in user).
* **Sync wiring:** `shop_profile` is in `PULL_TABLES`, `ENTITY_ALIAS`
  (`shopProfile`), the mutable entity list, `SyncEntities`, local outbox
  `_ledgerOwners`, `SyncPullApplier` handler + `tableOrder`, and
  `DataExporter`/`DataImporter`.
* **Client:** `ShopProfileRepository` (`SqfliteShopProfileRepository` /
  `CloudShopProfileRepository`) exposed as `AppBackend.shopProfile`; Settings
  shows the owner-only "Shop details" section with logo picker (512 px PNG,
  ≤ 200 KB). Printing is entirely frontend (`frontend/lib/core/printing/`) —
  no server round-trip beyond reading the profile.

## Round 3 data (schema v50)

* **Workers' price:** `products.workers_price_minor_units` travels with the
  product in sync pull/push, pos-api create/update/list and cloud mapping.
  Bulk-order lines snapshot the scaled price when a product/unit is picked.
* **Paid step:** `bulk_orders.paid_step_at` / `paid_step_by` are one-way.
  `pay_bulk_order` stamps them; zero-cash confirmation uses
  `mark_bulk_order_paid_step`. Release is rejected until Check and Paid.
* **Cash voids:** PENDING requests travel as ordinary movement data.
  APPROVED/REJECTED decisions go through `request_cash_void`,
  `approve_cash_void` and `reject_cash_void` JWT actions backed by privileged
  SQL functions; approved movements are excluded from drawer sums.
* **`sale_edit`:** immutable outbox entity containing the revision's
  before/after JSON, signed payment deltas and the stock operation payload.
  `sale_revisions` and `sale_payment_changes` are pulled after
  `sale_payments`. The pushed entity applies through `pos_sync_apply`'s
  `sale_edit` branch: the server recomputes the edit, posts the stock
  difference once under `source_kind 'SALE_EDIT'`, and a refused edit is a
  per-entry rejection (the rest of the batch still lands). Device B learns
  the edit from the pulled revision when its `revision_no` exceeds the
  local `edit_count`; the stock difference itself arrives through the
  pulled stock movements, never double-posted.

## Round 5 data (schema v52, migration 20270122000000_round5)

* **`faktur_city` (mutable):** the owner's city list (`faktur_cities`), pulled
  before `bulk_customers`, whose rows now carry `city_id`.
* **`bulk_order_reserve` (append-only):** the stock change of a faktur. Creating
  a faktur takes its whole quantity out of stock; an edit or cancel sends only
  the difference. The payload is a `stock_operations` row with its movements,
  and a replay is a no-op.
* **Takes move no stock.** `bulk_order_take` rows carry a null
  `stock_operation_id`. The new kind `LATER` marks goods left for pickup; a
  `TAKE` not before that line's `LATER` row is the pickup hand-over.
* **Payments:** the rows of one payment split over several fakturs share
  `group_id`.
* **Release** needs no payment any more.
* **Berari:** `pos_customer` with id `walk-in` always keeps the name Berari, no
  phone and no `deleted_at`, whatever a device sends; a credit sale to it is
  refused.
* **Credit:** `pos_credit_customer_balances` and the local query leave faktur
  debt out. It is shown only in Faktur.

* **Edited sales:** the stock change of an edit has the id
  `<revision id>:edit:<store id>:<product id>` on the till and on the server, so
  a pull never counts it twice. A dropped line's `SALE_DEDUCTION` becomes an
  `ADJUSTMENT_OUT` without a sale line. A void restores each line's first
  deduction, then posts one correction per store and product
  (`void-edit:<sale id>:...`) for what the edits moved.

This replaces the Phase 5 and Round 3 text above where they differ.

## Round 6 faktur sync

Faktur rows carry front balance, discount, archive and rest-moved fields.
Each payment belongs to one faktur. Front balance never contributes to revenue,
cost or profit. The discount is per biggest unit and falls back to the normal
price when absent.

Faktur, take, payment, reserve and pickup outbox entries carry the writer's
actor ID to select the stored grant. The server resolves the grant to the
actor. A batch ends before the same entity is sent with a different writer.
Sync accepts historical payments and LATER quantities against the final
faktur state while retaining refund and permission checks.

* **`purchase_void_request` (append-only):** one entry when a void is asked for
  and one when the owner decides (`PENDING`, `APPROVED`, `REJECTED`). The server
  moves the stock back itself through `pos_purchase_void_core`; other devices
  learn it from the pulled `direct_purchases` columns and stock movements.
* **Pulled columns:** `pos_products.discount_price_minor_units`, the new
  `bulk_orders` columns and the `direct_purchases` void columns. A key that is
  missing in an older device's payload changes nothing; an explicit null clears.
* **`bulk_customer_prices` is no longer pulled** and the app writes no new rows. Fixed prices per
  customer were replaced by the product's discount price. The gateway still
  answers for it: a device that is not updated yet asks for it, and one refused
  table ends its whole pull (found Dec 26 2026 by running both app versions
  against one server).
* **Cash on a faktur:** a tablet's shift id does not exist on the server, so cash
  payments and refunds of a faktur, and a ቀሪ እቃ cash refund, are booked on the
  shop's open server shift (`pos_ensure_shift`).
* **Waiting for the sale:** `sale_edit`, `void_request` and `sale_pickup` are
  deferred, not refused, while their sale has not arrived yet.
* **`sale_edit` snapshots:** `before_json` / `after_json` may arrive as text or
  as JSON; the server reads both.
* **Order in the outbox:** a cancelled or edited faktur is queued before its
  refund.
* **Home/Giveaway:** a sale to `giveaway` must have price 0, no payment and a
  reason; a zero price for any other customer, a loan or a faktur for it is
  refused.

Known limit: a purchase order that is fully received before its first push is
refused by the server. No screen creates purchase orders any more.

## Salesman sync (schema v54)

- Entities: `salesman_item`, `salesman_item_cost`, `salesman_customer`,
  `salesman_sale`, `salesman_payment`, `salesman_adjustment`. Payments and
  adjustments are append-only. Every write enqueues in its own transaction.
- The server applies a row for the user behind the stored actor grant, with the
  same rights as the app: a seller only adds sales and customers, a warehouse
  user only gives, the rest is the owner's.
- **Bought price:** `salesman_item_costs` is pulled only with an owner's live
  grant. The device licence alone never returns it, and no other pulled table
  or web answer carries it for a non-owner. When an owner signs in on a device
  the table's cursor starts from the beginning, so costs written earlier arrive.
- A sale waits (deferred, not refused) until its item and customer arrived.

## Pull list repaired (2026-12-25)

Tablets never asked the server for `purchase_revisions` and
`workers_pay_entries`, although both were pushed. A second device therefore
showed no purchase edits and a wrong workers' pay balance. Both are now in the
pull list, and existing devices fetch them from the beginning.

## Two devices against one server (2026-12-25)

`backend/supabase/tests/two_devices/run.sh` starts a throwaway shop on this
machine (local PostgreSQL, PostgREST and the real `sync` function) and runs
`frontend/test/integration/two_devices_local_test.dart`: one device works a
week, both then sell offline at the same moment, one edits the other's sale,
and every table and screen number must be equal on both. It only accepts
loopback addresses. The plain test run skips it.

What it found, all fixed:

- An edited purchase stopped all further syncing on the other device, and its
  stock was deducted twice on the device that made the edit.
- Fakturs, faktur customers and credit repayments never reached other devices
  (`customer_id` on those server tables is the shop; the customer is
  `pos_customer_id`).
- Workers' pay lost its `purpose`, a grouped faktur payment its `group_id`, and
  goods left for pickup (`LATER`) were refused.
- An edited sale's payment counted twice, and its edit history went missing.
- When two offline shifts are merged into the shop's one open shift, repayments,
  faktur payments and pickups now move with it.
- Purchases and workers' pay were recorded under whoever was signed in when the
  device synced, not under the person who did them.

Behaviour to know:

- One round is one request (`pull_many`), plus one when there is something to
  send. Until 2026-12-25 it was one request per table, about 46: one idle
  device alone made two million calls a month. A quiet device now makes about
  43,000 a month, and one sale costs each device about 12.
- The test's second device loses half of its requests, before or after the
  server did the work. Nothing may be lost or doubled by that.
- Rows younger than 15 seconds are sent again on the next round, because a
  slow writer can still add an older one (see `docs/api/synchronization-api.md`).
- An edit carries the time the server received it, so an offline edit shows a
  later time on the other devices.
- Suppliers, purchase orders and the audit log stay on their own device.

## One truth on every device (2026-12-25)

`SEED=<number> bash backend/supabase/tests/two_devices/run.sh` plays a busy
shop: a random mix of browsers, phones and computers presses 57 different
actions in random order while connections break and come back, and then every
table and every screen number must be equal everywhere
(`frontend/test/integration/busy_shop_local_test.dart`). CI plays four of
them (`whole-shop`). It found that devices could stay different forever. The
rules since then:

- **The server's row wins on a device that has nothing unsent for it.** Dates
  are not compared: a device whose clock runs ahead used to keep its own row
  for good. An entry in the refused list does not count as unsent.
- **Every answer brings the server's row.** When a staged change of a record
  that can change is applied or refused, the trigger `send_again` on
  `sync_mirror` stamps the row (`received_at`), so the next pull carries it. The
  products of returned goods come too, for their average cost.
- **A refused action is undone on its device** (`SyncPullApplier.undoRefused`):
  sale edit, purchase edit, waiting goods given or cancelled, a warehouse list
  line, a faktur's reservation. The entry stays in the refused list. Two people
  who change the same sale or purchase offline: the first to arrive stays.
- **Fakturs merge.** Two devices that edited different things on one faktur both
  keep their change; the payload carries what the device started from.
- **Goods sold twice offline.** The sale stays and the owner counts the item
  (inventory conflicts). A faktur takes what there is, and `settle_short_fakturs`
  gives it the rest when goods come in. Until the count, the apps show 0 and the
  browser the recorded rest.
- **Goods for later:** the first giving or cancelling to arrive counts. One
  cancellation of several lines lands as a whole or not at all.
- **A void needs no second password.** After each push the device sends the
  owner's voids with that owner's actor grant (`owner_void_session`).
- **A void the cloud decided otherwise.** A purchase whose goods were already
  sold elsewhere, or that somebody changed first, stays: the void is undone on
  its device and stands in the refused list with the reason. A sale somebody
  else already voided keeps their name and reason. A request approved on one
  device and turned down on another ends as voided, because the goods and the
  money went back.
- **A purchase edit carries no item name:** the server writes its own, and the
  device that made the edit takes the server's lines too.
- **A deleted worker keeps a row on the server** (`deleted_at`), also when it is
  deleted on the web and never sold anything. Without it a phone that was
  offline never heard of it and still let the worker sign in.
- **A purchase, its lines and its edits come in separate pages.** An edit made
  in between left old lines beside the new ones, so the last edit
  (`purchase_revisions.new_lines_json`) says which lines count.
- **A sale's totals and what was paid follow the cloud** when nothing about it
  waits here and both have the same number of edits.
- **A void whose answer got lost** asks for the cloud's row (`send_again`)
  before its entry goes, because the pull passed over it while it waited.
- **An edit made elsewhere waits for the answer to the one made here.** Both
  have the same number, so the pull stops at that row and asks again.
- **Lines a refused faktur change added** go away again on that device.
- **The owner's stock count** is held up only by offline sales whose goods are
  not taken off yet, not by the settled lines of another waiting sale.
- **An entry says who was signed in** (`signed_in`), so an item the owner
  changed offline is not refused because a cashier was signed in later.
- **A sale made offline is accepted** although the item was hidden, its store
  closed or its customer deleted meanwhile; the customer comes back.
- **A store** can be deleted when nothing is in stock there; its empty stock
  rows go with it. If another device brought goods meanwhile, it is refused and
  the store comes back.

## Old and new app versions together (2026-12-26)

The server is updated first; a phone may stay on the version before Round 6
(v52) for weeks. Both were run against one server:

* The old app's sales, purchases, fakturs and payments arrive right, and the
  other devices show the right numbers.
* The old app itself can show wrong drawer money: it cannot read some of the
  newer rows and steps over them. Its first start after the update reads the
  whole shop once more (`docs/DATABASE.md`, v54), and then it shows what the
  others show.
* Amounts: every money column on the server is `bigint`. Two on
  `picklist_items` were `integer` until `20270124000000_salesman.sql`, so a
  warehouse line above 21,474,836.47 birr was refused.

## Keeping the server small (2026-12-25)

The free plan holds 500 MB. Measured on a local PostgreSQL, a sale of three
items takes about 8.8 KB with its indexes, of which 1.7 KB is its copy in
`sync_mirror` and 2 KB its warehouse list. `pos_tidy(customer)`, called by
`sync` after about one push in 50, deletes:

- `sync_mirror` rows that were APPLIED more than 60 days ago. Waiting and
  rejected rows stay. A device that sends such a row again is safe: applying
  every staged row of the two-device test a second time created no second
  sale, payment, stock movement or cash row.
- warehouse lists that were finished or deleted more than 90 days ago. Devices
  keep their own copy.
- rate-limit counters older than two days.

What stays is about 5 KB a sale: 30 sales a day are about 165 MB in three
years, 60 a day about 330 MB, plus fakturs and purchases. Photos are not in
these numbers. Sales, money and stock rows are never deleted.
