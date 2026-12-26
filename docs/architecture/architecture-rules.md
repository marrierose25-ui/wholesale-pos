# Architecture Rules — Wholesale POS

The rules every change must keep. `frontend/test/architecture_test.dart` checks
the ones a machine can check.

## Layers

| Rule | What it says |
| --- | --- |
| **L1** | Nothing under `frontend/lib/core/` imports from `frontend/lib/features/`. Domain types live in `pos_core`, interfaces in `pos_contracts`. |
| **L2** | The web graph (`main_web.dart` and everything it reaches) never touches `sqflite`, `dart:io`, `path_provider` or `LocalDatabase`. |
| **L3** | `backend/supabase/migrations/` is the only server schema. No SQL anywhere else describes it. |
| **L4** | The device schema version is defined once: `LocalDatabase.schemaVersion` in `pos_local_engine`. Changes go through `_onUpgrade`, in one transaction, and keep the data. |
| **L5** | Every business write and its outbox entry share one transaction. Do not split or merge transactions without a reason and a test. |
| **L6** | Feature widgets never hold a raw `Database`. They get repositories from `AppBackend`. |
| **L7** | No adapters or compatibility layers. Converge on the package structure. |
| **L8** | `pos_cloud_engine` imports no Flutter, `sqflite`, `dart:io` or `path_provider`. It is the only home of cloud repositories and `pos-api` transport. |

## Synchronization

| Rule | What it says |
| --- | --- |
| **S1** | Transactional outbox: a write without its outbox row is a bug, also while sync is off (`NoopSyncBackend`). |
| **S2** | A JSON restore deletes every `sync_cursor:*` key, so the device pulls everything again. |
| **S3** | A JSON restore never carries `license_code`, `activation_code` or device ids. The device must be activated again. |
| **S4** | A `.bak` copy is written before any schema change. |
| **S5** | The `demo` cashier account is permanent, cannot be deactivated, and gets a random password per shop. |
| **S6** | Stock has one truth, `store_inventory.on_hand_milliunits`; movements are append-only and carry a stable identity per sale line. Stock never goes below zero. A shortage found by sync keeps the sale and records a conflict. Only stores with `pos_direct_deduction` are sold from directly. |

## Security

| Rule | What it says |
| --- | --- |
| **Sc1** | Web sessions are stateless HMAC-SHA256 tokens `{ sub, cid, role, tv, iat, exp }`. A changed password or a deactivated account bumps `token_version`, which ends old sessions. |
| **Sc2** | Passwords: PBKDF2-HMAC-SHA256, 210,000 rounds, random salt per user, constant-time compare, at least 12 characters for an owner and 8 for others. |
| **Sc3** | Licenses are signed with Ed25519. The public key is built in; the signing seed never enters the repository. |
| **Sc4** | `customer_id` comes only from the verified session or license, never from a request body. Every query is filtered by it, because the service key bypasses row level security. |
| **Sc5** | Phone numbers are stored in one form (`0[79]` and 8 digits; `+252` numbers are converted). |
| **Sc6** | Every write emits an audit record. |
| **Sc7** | `pos` lets a worker search and sell stock, never manage it. Cost prices are removed on the server for anyone without the right to see them. |
| **Sc8** | One activation code is one business with unlimited devices. `register_device` decides admission under a lock; `list_devices` and `deactivate_device` are owner-only. A license names a device, it does not prove the hardware (see `docs/LICENSING.md`). |
| **Sc9** | Rate limits live in the database (`rate_limit_buckets`), keyed by HMAC digests: per activation code, per source hint, and one global limit, which is the real guarantee. |

## Ask before changing

Sync semantics, licensing, permissions, money rules, and public API contracts.

## Before a change is done

- [ ] `flutter analyze --fatal-infos` exits 0 and `flutter test` passes
- [ ] `flutter build web --release -t lib/main_web.dart` works
- [ ] `deno fmt --check`, `deno check` and `deno test` pass for the functions
- [ ] the SQL suites pass on an empty local PostgreSQL 17
- [ ] every affected document is updated
