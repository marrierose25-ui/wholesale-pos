# API Reference — Wholesale POS

Reference documentation for the POS API, synchronization endpoints, licensing service, and error contracts.

## Modules

| Document | Description |
| ---------- | ------------- |
| [Authentication](authentication.md) | Login, setup_owner, session management, JWT claims |
| [pos-api actions](pos-api.md) | Every action, who may call it and what it answers |
| [Synchronization API](synchronization-api.md) | Push/pull protocol, outbox schema, cursor semantics |
| [Licensing API](licensing-api.md) | Ed25519 activation flow, device binding, expiration handling |
| [Error Handling](error-handling.md) | HTTP status codes, error shape, retry strategies |

## Base URL

Everything here but sync and activation is one Edge Function:

```text
https://<YOUR_PROJECT>.supabase.co/functions/v1/pos-api
```

## Request Shape

Every action uses `POST` with a JSON body:

```json
{
  "action": "insert_sale",
  "payload": { ... }
}
```

Read-only actions also use `POST`; there is no GET action transport.

## Response Shape

**Success:**

```json
{ "ok": true, ...data }
```

**Business error (client-resolvable):**

```json
{ "ok": false, "error": "Sale not found.", "code": "NOT_FOUND" }
```

**Server error (retry-safe):**

```json
{ "ok": false, "error": "Internal error." }
```

The status codes are in [Errors](error-handling.md).

## Authentication

Include a JWT in the `Authorization` header:

```text
Authorization: Bearer <jwt_token>
```

JWT fields: `{ sub: userId, cid: customerId, role, tv: tokenVersion, exp }`.

Six actions (`login`, `setup_owner`, `has_users`, `issue_actor_grant`, `owner_void_session`, `password_session`) use unauthenticated transport. `owner_void_session` requires a signed device license and an owner's actor grant; `password_session` a license and the person's own grant. `issue_actor_grant` still requires the user's password and a signed device license.

## Rate Limits

Sign-in, first owner, code checks and activation are counted in the database
(`rate_limit_hit`): HTTP 429 with `retry_after_seconds`. Sync has its own limits
per device and per shop. Signed-in `pos-api` actions have none.
