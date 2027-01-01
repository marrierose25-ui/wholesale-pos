# Authentication API

All actions use `POST /functions/v1/pos-api` with a JSON body. Success fields are top-level alongside `ok: true`; there is no nested `data` envelope.

## Actions

### `login`

Authenticate with username/password. Returns a JWT.

**Body:**

```json
{
  "activation_code": "shop-activation-code",
  "username": "admin",
  "password": "secret123"
}
```

**Response (success):**

```json
{
  "ok": true,
  "token": "eyJhbGciOiJIUzI1NiIs...",
  "user_id": "uuid",
  "username": "admin",
  "customer_id": "uuid",
  "role": "owner",
  "permissions": [],
  "expires_at": "2026-11-28T11:00:00Z"
}
```

**Errors:**

- `"Invalid credentials."` — 401 (unknown, inactive, or wrong-password accounts are deliberately indistinguishable)
- `"Too many attempts. Retry in Ns."` — 429, with `retry_after_seconds`
- Invalid or revoked activation/license proof — 403

### `setup_owner`

Bootstrap the first owner account on a fresh shop. Idempotent — safe to call repeatedly.

**Body:**

```json
{
  "activation_code": "shop-activation-code",
  "username": "0912345678",
  "password": "strongPassword123!"
}
```

A native first-owner bootstrap may instead send `user_id`, `pw_salt`, and `pw_hash` without a plaintext password. That path proves possession of a replayable verifier, so it returns a session-less `created` or `reconciled` result and never issues an owner JWT.

**Response (plaintext success):**

```json
{ "ok": true, "token": "...", "user_id": "uuid", "customer_id": "uuid", "role": "owner" }
```

**Response (pre-hashed create or same-owner reconcile):**

```json
{ "ok": true, "created": true, "user_id": "uuid", "customer_id": "uuid", "role": "owner" }
```

**Errors:**

- `"Owner already exists."` — 409 (call `login` instead)

### `has_users`

Check whether the tenant has any registered users. Used by the provisioning flow.

**Body:**

```json
{ "activation_code": "shop-activation-code" }
```

**Response:**

```json
{ "ok": true, "has_users": false }
```

### `issue_actor_grant`

Mint a short-lived, device-bound grant for native synchronization after verifying both the signed device license and the user's password. This is a public transport action but requires both credentials; it does not accept a session JWT as a substitute for the password.

**Body:**

```json
{
  "license": "<signedLicenseCode>",
  "username": "0912345678",
  "password": "userPassword"
}
```

**Response (success):**

```json
{
  "ok": true,
  "grant": "<opaqueGrant>",
  "expires_at": "2026-11-28T11:00:00Z",
  "user_id": "uuid",
  "role": "cashier",
  "customer_id": "uuid"
}
```

Send the raw grant as `actorGrant` on sync outbox entries. The gateway stores only its SHA-256 digest. Password or token-version changes, user deactivation, and device deactivation invalidate grants. Invalid credentials return 401; repeated failures return 429.

### `owner_void_session`

A session for ten minutes that can only void and decide voids (and requests), for a device that sends offline voids. It takes the signed device license and that person's actor grant for this device; no password. The person must be an owner, or have `yes` for `sale_void`, `purchase_void` or `approve_requests`; the token carries their real role. Anyone else is refused (403), an unknown or expired grant too (401).

**Body:** `{ "license": "<signedLicenseCode>", "grant": "<opaqueGrant>" }`

**Response:** `{ "ok": true, "token": "<jwt>", "user_id": "uuid" }`

### `password_session`

A session for ten minutes that can only call `change_password` and `reset_password`, so that a phone or PC changes a password in the cloud first. It takes the signed device license and that person's actor grant for this device. The two actions keep their own checks: the current password for one's own, an owner for somebody else's. An unknown or expired grant is refused (401).

**Body and response:** as `owner_void_session`.

---

## Session Management

### Token revocation

Changing a password bumps the `token_version`. All existing JWTs for that user become invalid on next use (the server checks `tv` against the stored version). No explicit logout needed.

### Too many tries

10 tries a minute for one username of a shop; then 429 with
`retry_after_seconds`. Counted in the database, so a restart does not reset it.

---

## Password Policy

| Role | Minimum length |
| --- | --- |
| Owner | 12 characters |
| All others | 8 characters |

Passwords are hashed with PBKDF2-HMAC-SHA256 at 210,000 iterations with a per-user random 16-byte salt. A hash with fewer iterations is made again at the next sign-in.

---

## Phone Number Canonicalization

Ethiopian numbers are accepted in these forms and stored in canonical form:

- `09XXXXXXXX` or `07XXXXXXXX`
- `+2519XXXXXXXX` or `+2517XXXXXXXX` (converted to 09/07 prefix)

Invalid formats return `"Invalid phone number format."` (400).
