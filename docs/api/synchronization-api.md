# Synchronization API

Faktur refund groups include `bulk_order_cancels` rows identifying the
cancelled lines. These rows are append-only. Their `refund_method` is empty,
not null, when no money went back, on every device.

Warehouse takes and give undos travel in the same groups as before. Items and
customers that arrive through the sync are written to the audit log by the
server, with the signed-in user as the actor.

`action_requests` rows are pushed and pulled like other records (entity
`action_request`); a sale pushed by someone without the right is stored and
noted, never refused.

Picklist item rows carry `qty_scale` alongside `requested_qty` and
`taken_qty`. The scale is 1 for whole units and 1000 for thousandths.
Messages without the scale retain the stored scale when merging an existing row.

The native POS uses a transactional outbox. Local writes commit with an outbox row; a background worker pushes pending entries and pulls cloud changes. Inventory stock movements use the same synchronization pipeline but have their own durable identities and conflict rules.

## Transport and authentication

All synchronization actions use:

```text
POST /functions/v1/sync
Content-Type: application/json
```

The request body contains `license`, a signed device license. There is no sync JWT or Supabase service key in the client. The gateway verifies the license signature, expiry, revocation state, tenant, and registered device before every operation.

A license authenticates a device, not a human operator. Entries that create actor-attributed records carry an opaque `actorGrant` obtained from `pos-api`'s `issue_actor_grant` action. The gateway stores only its SHA-256 digest and resolves the live user server-side. Actor IDs supplied in a payload are not trusted.

Supported actions:

- `push` — stage outbox entries and run the server-owned apply pass.
- `pull_many` — read every table's news with one request (what the app uses).
- `pull` — read one table's delta page.
- `recover` — re-run selected quarantined entries through normal validation.
- `ping` — verify connectivity, license, tenant, and the number of active devices.

## Push protocol

### Local outbox

A local `sync_outbox` row contains the entity type and ID, operation, JSON payload, tenant and device identity, creation time, and acknowledgement state. Unacknowledged rows survive app restarts and are retried. The cloud mirror is staging, not a second operational source of truth.

### Push request

```json
{
  "action": "push",
  "license": "<signedLicenseCode>",
  "entries": [
    {
      "entryId": "outbox-42",
      "entityType": "sale",
      "entityId": "sale-uuid",
      "operation": "INSERT",
      "payload": { "...": "sale and sale items" },
      "actorGrant": "<opaque actor grant>"
    }
  ]
}
```

`actorGrants` may additionally map claimed actor IDs to grants for records with multiple actors. At most 500 entries, an 8 MB request body, and a 6 MB individual payload are accepted. Ledger entities are append-only in the mirror; mutable master data may be restaged by a newer edit.

### Push response

```json
{
  "ok": true,
  "stored": 1,
  "deferred": 0,
  "results": [
    {
      "entryId": "outbox-42",
      "entityId": "sale-uuid",
      "status": "applied"
    }
  ]
}
```

| Status | Meaning | Client action |
| ------ | --------- | ------------- |
| `applied` | The server apply pass accepted the entry. | Acknowledge the outbox row. |
| `rejected` | Permanent validation failure; the reason is included. | Quarantine for operator correction; do not report success. |
| `stored` | Safely staged but not yet applied. | Keep pending and retry. |
| `deferred` | Actor authorization or another retryable prerequisite is unresolved. | Keep pending; do not acknowledge. |
| `failed` | The entry could not be staged or processed safely. | Keep pending and retry with backoff. |
| `retryable` | Compatibility status for a retryable apply failure. | Keep pending and retry. |

A top-level `ok: false` means at least one entry failed to stage. Per-entry verdicts remain authoritative.

### POS inventory conflicts

When an offline sale reaches cloud stock that is insufficient:

- The sale remains recorded.
- Its stock deduction is rejected, and no balance becomes negative.
- A durable inventory conflict records the sale line, requested movement, store, product, quantity, and reason.
- The push verdict is `deferred`, with an `INVENTORY_CONFLICT:` reason.
- The outbox entry remains unacknowledged and must not be displayed as successfully inventory-synchronized.

An owner can list and resolve the conflict through `pos-api`. Resolution records an owner decision and audit note; it does not manufacture stock or turn a rejected movement into an applied deduction.

### Recovery

```json
{
  "action": "recover",
  "license": "<signedLicenseCode>",
  "entries": [
    { "entryId": "outbox-42", "entityType": "sale", "entityId": "sale-uuid" }
  ]
}
```

Recovery requeues only rejected mirror rows for the authenticated device and reruns the normal apply path. Applied rows are never reapplied. The response contains per-entry statuses, including `missing` when no rejected record matches.

### Connectivity probe

```json
{ "action": "ping", "license": "<signedLicenseCode>" }
```

```json
{ "ok": true, "customer_id": "uuid", "seats_active": 2 }
```

## Pull protocol

A keyset cursor is ordered within one table, so every table keeps its own cursor.

### One request per round

```json
{
  "action": "pull_many",
  "license": "<signedLicenseCode>",
  "limit": 1000,
  "pages": [
    { "table": "sales", "cursor": { "received_at": "2026-11-28T10:00:00Z", "id": "sale-uuid" } },
    { "table": "sale_items" }
  ]
}
```

`pages` lists each table once, parents before children. One database query (`pos_sync_changed`) finds the tables with rows past their cursor; only those are read.

```json
{
  "ok": true,
  "pages": [
    { "table": "sales", "rows": [], "next_cursor": { "received_at": "2026-11-28T10:00:05Z", "id": "sale-uuid" }, "has_more": false }
  ],
  "next": null
}
```

A table that is missing from `pages` has nothing new. The answer stops after a table with `has_more`, or once it holds 2,000 rows; `next` then names the first table that was not looked at. The client finishes the open table with `pull` and asks again from `next`. The server must be deployed before an app that sends `pull_many`.

### One table

`pull` takes exactly one table per call. The app uses it to finish a long table.

### Pull request

```json
{
  "action": "pull",
  "license": "<signedLicenseCode>",
  "since": "1970-01-01T00:00:00Z",
  "tables": ["sales"],
  "limit": 1000
}
```

For subsequent pages, pass the returned cursor:

```json
{
  "action": "pull",
  "license": "<signedLicenseCode>",
  "tables": ["sales"],
  "cursor": { "received_at": "2026-11-28T10:00:00Z", "id": "sale-uuid" },
  "limit": 1000
}
```

`limit` defaults to 1000 and is capped at 1000. A first pull may omit `since` and `cursor` to start at the tenant's earliest retained row.

### Pull response

```json
{
  "ok": true,
  "changes": { "sales": [] },
  "server_time": "2026-11-28T10:01:00Z",
  "next_cursor": { "received_at": "2026-11-28T10:00:00Z", "id": "sale-uuid" },
  "has_more": false
}
```

`next_cursor` never passes rows younger than 15 seconds, so those come again on the next pull. A row is stamped when its transaction starts and becomes visible when it commits: without this, a slow writer's rows could be skipped for good. It is null when no row on the last page is that old.

The client applies each page in one local transaction and persists `next_cursor` only after that transaction commits. It continues while `has_more` is true.

### Dependency order

Parents come before children. The list is `CloudSyncPuller.tableOrder` in
`pos_local_engine`; what each table sends is `PULL_TABLES` in
`functions/sync/index.ts`. `salesman_item_costs` is answered only with an
owner's live grant.

### Stock movement feed

`stock_movements` is different from mutable master data:

- Only `APPLIED` movements are returned.
- Rows are ordered by globally assigned `cloud_seq`.
- The first request uses cursor `{ "seq": "0" }` or no cursor.
- Subsequent requests use `next_cursor`, for example `{ "seq": "1842" }`.
- Rejected deductions and their conflict records are not stock deltas.

A movement's deterministic identity is `stock:<sale_item_id>:deduct` or `stock:<sale_item_id>:restore`. The local applier records an already-known identity without applying its delta twice. Snapshot watermarks prevent an older `store_inventory` snapshot from overwriting a movement-adjusted balance, and unsynchronized local movements block unsafe snapshot replacement.

## Cursor storage and retries

Each table's last committed cursor is kept locally under `sync_cursor.<table>`. These settings are excluded from data exports. Ordinary cursors contain `received_at` and `id`; the stock movement cursor contains `seq`.

Network failures use bounded exponential backoff. Login, explicit refresh, and foreground transitions may boost a retry. A 401 or expired actor grant requires renewed authorization; a deferred entry stays queued. A 429 response honors `retry_after_seconds`.

## Deletion and compatibility

Soft-deleted rows carry `deleted_at`. The pull applier processes the tombstone according to the owning table's rules; stock movements are append-only and are never deleted by a pull. Repeated pulls are safe because row identities, movement identities, sequence watermarks, and local transaction boundaries prevent duplicate application.

Historical manual sales and old inventory-linked sale rows without a store reference remain readable. They do not participate in ordinary stock deduction. New direct inventory sales require an explicitly eligible store.
