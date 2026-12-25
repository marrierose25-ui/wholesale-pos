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

A session for ten minutes that can only void and decide voids, for a device that sends an owner's offline voids. It takes the signed device license and that owner's actor grant for this device; no password. A cashier's grant is refused (403), an unknown or expired one too (401).

**Body:** `{ "license": "<signedLicenseCode>", "grant": "<opaqueGrant>" }`

**Response:** `{ "ok": true, "token": "<jwt>", "user_id": "uuid" }`

---

## Session Management

### Token revocation

Changing a password bumps the `token_version`. All existing JWTs for that user become invalid on next use (the server checks `tv` against the stored version). No explicit logout needed.

### Throttle tracking

Attempt counts reset after 1 minute of inactivity. Lockout duration is 5 minutes from the 10th failed attempt.

---

## Password Policy

| Role | Minimum length |
| --- | --- |
| Owner | 12 characters |
| All others | 8 characters |

Passwords are hashed with PBKDF2-HMAC-SHA256 at 210,000 iterations with a per-user random 16-byte salt. Legacy hashes (pre-migration) are upgraded automatically on next login.

---

## Phone Number Canonicalization

Ethiopian numbers are accepted in these forms and stored in canonical form:

- `09XXXXXXXX` or `07XXXXXXXX`
- `+2519XXXXXXXX` or `+2517XXXXXXXX` (converted to 09/07 prefix)

Somali numbers:

- `+252XXXXXXXX` stored as-is.

Invalid formats return `"Invalid phone number format."` (400).
