# Error Handling Reference

## Response envelope

Every `pos-api` response places result fields directly alongside `ok`:

```json
{
  "ok": true,
  "id": "uuid"
}
```

```json
{
  "ok": false,
  "error": "Human-readable message.",
  "code": "OPTIONAL_ERROR_CODE"
}
```

Client code should branch on `ok` first. Action-specific fields such as `inventory_status` and `conflict_ids` carry structured recovery information. The sync gateway uses the same top-level convention but is authenticated by a signed license rather than a JWT.

## Business-error codes

Returned with HTTP 400–403:

| Code | Meaning | Retry? |
| ------ | --------- | -------- |
| `NOT_FOUND` | Entity doesn't exist | No — fix input |
| `CONFLICT` | Unique constraint violated | No — resolve collision |
| `FORBIDDEN` | Insufficient role (non-owner accessing OWNER_ONLY action) | No |
| `UNAUTHORIZED` | Invalid or expired JWT | Retry after re-login |
| `THROTTLED` | Too many login attempts | Wait (lockout duration) |
| `INVALID_INPUT` | Field validation failed | No — fix input |
| `LICENSE_EXPIRED` | License past expiry | Renew license |
| `LICENSE_REVOKED` | License deactivated by admin | Contact support |

## HTTP status mapping

| Status | Meaning | Typical cause |
| -------- | --------- | --------------- |
| 200 | OK | Success |
| 400 | Bad Request | Malformed JSON, missing field |
| 401 | Unauthorized | Missing or invalid JWT |
| 403 | Forbidden | Wrong role, owner-only action, demo-user restriction |
| 405 | Method Not Allowed | Used GET on POST-only action |
| 409 | Conflict | Duplicate unique key, or sale preserved with conflicted/unreconciled inventory |
| 423 | Locked | Login throttle lockout |
| 500 | Internal Server Error | Unexpected exception in Edge Function |

## Retry guidance

| Scenario | Strategy |
| ---------- | ---------- |
| Network timeout / 500 | Exponential backoff, max 3 retries |
| 401 / 403 | Invalidate cached credentials; prompt re-login |
| 423 (throttle) | Back off for the stated lockout window (usually 5 min) |
| 409 (ordinary conflict) | Refresh the entity and resolve the collision before retrying |
| 409 (`inventory_status: CONFLICT` / `UNRECONCILED`) | Keep the recorded sale visible; do not treat inventory as synchronized; route durable `conflict_ids` to an owner |
| `LICENSE_EXPIRED` | Block write path; show renewal UI |

## Preserved POS inventory conflicts

`insert_sale` may return HTTP 409 while still successfully recording the sale. This occurs when a synchronized offline sale lacks cloud stock, or when its inventory synchronization remains incomplete:

```json
{
  "ok": false,
  "error": "The sale was preserved, but its inventory deduction is conflicted.",
  "id": "sale-uuid",
  "inventory_status": "CONFLICT",
  "conflict_ids": ["stock:sale-item-uuid:deduct"]
}
```

Inventory status values are `MANUAL`, `APPLIED`, `CONFLICT`, and `UNRECONCILED`. Only `MANUAL` and `APPLIED` mean no inventory deduction is pending. The client must retain the sale ID and conflict IDs, surface the unresolved state, and avoid a generic retry loop that assumes the sale was refused. Owner resolution records a reconciliation decision; it does not create stock.

Ordinary validation failures such as `INVENTORY_STORE_REQUIRED`, `INVENTORY_PRODUCT_INACTIVE`, and `INVENTORY_INSUFFICIENT_STOCK` reject a new direct sale transaction. The preserved-conflict response applies specifically to synchronization of an already-recorded offline sale.

Never retry 4xx errors blindly — most indicate invalid input or authorization. The preserved inventory conflict is an explicit exception requiring reconciliation rather than blind mutation replay.

## Null-safety convention

Fields omitted from the response are null, never absent. Client code must treat missing values as `null`, not as "no data". This avoids optional-chaining bugs in the Dart layer.

## Edge Function crash handling

If an unhandled exception escapes the handler, the edge function returns:

```json
{ "ok": false, "error": "Internal error." }
```

with HTTP 500. The message is intentionally generic to avoid leaking internal details. Retry with backoff; if it persists beyond 3 attempts, surface a warning to the user and continue operating offline.
