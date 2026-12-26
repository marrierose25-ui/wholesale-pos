# Development Guide — Wholesale POS

**Purpose:** Developer setup, build commands, testing, and workflow guide for the Wholesale POS project.

**Date:** 2026-11-28

---

## Project Structure

The project uses a 4-package architecture distributed under `backend/dart/`:

| Package | Path | Purpose | Runtime Dependencies |
| --- | --- | --- | --- |
| `pos_core` | `backend/dart/pos_core` | Pure Dart, zero dependencies. All business entities. | — |
| `pos_contracts` | `backend/dart/pos_contracts` | Contract/interface definitions. | `pos_core` |
| `pos_local_engine` | `backend/dart/pos_local_engine` | Local SQLite engine. | `sqflite_common_ffi`, `pos_contracts`, `pos_core` |
| `pos_cloud_engine` | `backend/dart/pos_cloud_engine` | Cloud transport, sync gateway, cloud repos. | `http`, `uuid`, `pos_contracts`, `pos_core` |
| `wholesale_pos_app` | `frontend/` | Flutter application composition (package name `wholesale_pos_app`). | All Flutter SDK + plugins; `pos_contracts`, `pos_local_engine`, `pos_cloud_engine` |

**Entry points:**

- `frontend/lib/main.dart` — Native (Flutter + SQLite + local repos)
- `frontend/lib/main_web.dart` → `app_shell.dart` — Web/PWA (Flutter + CloudBackend)

---

## Build Commands

| Command | Description | Expected Result |
| --- | --- | --- |
| `flutter analyze --fatal-infos` | Static analysis, fail on infos | Required before completion (run from `frontend/`) |
| `flutter test` | Full test suite | Required before completion (run from `frontend/`) |
| `flutter build web --release -t lib/main_web.dart` | Web release build | Required for cloud-path changes (run from `frontend/`) |
| `flutter build windows --release` | Windows release build | Required for native-path changes (run from `frontend/`) |
| `flutter build apk --release` | Android release APK | Release gate; database integration also runs in CI |
| `supabase functions deploy pos-api --no-verify-jwt` | Deploy Edge Function | Manual; per `docs/LICENSING.md`; functions live in `backend/supabase/functions/` |
| `graphify update .` | Incremental knowledge graph rebuild | Cheap; no LLM needed; runs on changed files only |

---

### Google Drive backup in a build

One Google client serves Windows and Android. Make it once:

1. https://console.cloud.google.com : new project, then enable "Google Drive
   API".
2. "Google Auth Platform": app name, support e-mail, audience External. Under
   Data access add the scope `.../auth/drive.file`. Then Audience > **Publish
   app** (In production). In "Testing" every connection dies after 7 days.
3. Clients > Create client > type **TVs and Limited Input devices**. Copy the
   client id and secret.
4. Build with `--dart-define=DRIVE_CLIENT_ID=...` and
   `--dart-define=DRIVE_CLIENT_SECRET=...`. Keep both out of the repository.

## Test Suite

- The historical pre-POS-inventory baseline was 689 passed, 1 skipped; current results must come from the latest run, not that baseline
- Widget/layout tests pump real screens through both shells (native `main.dart`, web `app_shell.dart`)
- `two_devices_local_test.dart` — two devices syncing through the real `sync` function on this machine; skipped unless started by `backend/supabase/tests/two_devices/run.sh`, which afterwards tries to break into that shop (`break_in.ts`)
- `busy_shop_local_test.dart` — a random mix of browsers, phones and computers pressing every action, all of which must end equal; `SEED=<number>` (and `WEBS=`, `PHONES=`, `PCS=`, `STEPS=`) with the same `run.sh`
- `sync_matrix_live_test.dart` — integration test hitting live endpoints; **skipped by default**. Requires ALL SIX variables: `MATRIX_CODE`, `MATRIX_USER`, `MATRIX_PASS`, `MATRIX_LICENSE_URL`, `MATRIX_API_URL`, `MATRIX_SYNC_URL` (there is no default host). Any URL containing the production project ref `trcthxyyuapwavzeisvm` is refused before any network call — point it at a staging project only
- Repository tests exercise the **same** repository classes the app uses (not mock-based)
- Test files mirror `frontend/lib/` structure: `frontend/test/` covers `core/...`, `features/...`

**Running specific test groups** (from `frontend/`):

- `flutter test test/core/` — core repo tests (repositories, database, licensing, sync)
- `flutter test test/features/` — feature widget/layout tests
- `flutter test test/core/sync/` — sync-specific tests
- `flutter test test/core/repositories/pos_inventory_stock_test.dart` — native POS stock, atomicity, void, and backup/restore
- `flutter test test/core/sync/stock_movement_pull_test.dart` — movement-feed reconciliation
- `flutter test test/core/cloud/cloud_repositories_test.dart` — cloud sale conflict handling

Refresh the demo seed with UPDATE_DEMO_SEED=1 flutter test test/tools/generate_demo_seed_test.dart (do this whenever schemaVersion changes).
PowerShell: `$env:UPDATE_DEMO_SEED="1"; flutter test test/tools/generate_demo_seed_test.dart; Remove-Item Env:UPDATE_DEMO_SEED`

---

## Knowledge Graph Management

**Command:** `graphify update .`

- Incremental rebuild — only re-processes changed files
- No LLM needed; structurally extracts entities and relationships
- Outputs: `graphify-out/graph.json` (interactive HTML, GraphRAG-ready JSON, plain-language GRAPH_REPORT.md)
- Use `/graphify query "<question>"` to ask questions against the graph
- Build one when you expect many questions against this corpus, the corpus is large or unfamiliar, or structural questions (communities, bridges, import cycles) are needed

**Fast path:** If `graphify-out/graph.json` already exists, jump straight to `graphify query "<question>"` — no need to rebuild unless files changed.

---

## Stage Progression and Current State

The architecture migration into `frontend/` + `backend/dart/` packages is complete. Historical baseline results are retained below; current change acceptance is determined only by the latest verification run. Key milestones:

| Stage | Completed | Current Focus |
| --- | --- | --- |
| **Stage 1** | Domain extraction (`pos_core`, `pos_contracts`, `pos_local_engine`, `pos_cloud_engine`) | Baseline established |
| **Stage 2** | Cloud backend separation (`AppBackend` seam) | In progress |
| **Stage 3** | Shell convergence (NativeBackend + AppBackend) | Deferred per Stage 9 requirements |
| **Stage 4** | Repository extraction from monolith | Completed |
| **Stage 5** | Repository responsibility map audit | Completed |
| **Stage 6** | Local engine migration | In progress |
| **Stage 7** | Cloud sync migration (`pos_cloud_engine`) | Completed |
| **Stage 8** | Supabase API modularization (index.ts → router + 28 files) | Completed |
| **Stage 9** | Documentation and schema reconciliation | Completed |
| **Stage 10** | Root cleanup, governance (`CLAUDE.md`, `.claude/rules/`), release-readiness audit | Completed |

**Required verification gates:**

- `flutter analyze --fatal-infos`
- Focused POS inventory/cloud/sync tests and full `flutter test`
- `flutter build web --release -t lib/main_web.dart`
- `flutter build windows --release`
- `deno fmt --check backend/supabase/functions`
- `deno check` for `pos-api`, `sync`, and `licensing`
- All licensing, pos-api, and sync Deno tests
- PostgreSQL cold migration replay, POS inventory integrity, and two-session concurrency
- `android-database` in CI: every `integration_test/*_test.dart` on Android 7
  (the oldest one the app installs on) and 14 (no iOS app is planned; the iOS
  job was removed 2026-12-13)
- `windows-app` in CI (three rounds of random presses, with pictures of the
  screen when one fails): the whole app pressed through as a Windows program
- `android-update` in CI: the version the client has is updated to this one, and
  the app is killed again and again while it sells; no row may be lost
  (`frontend/integration_test/upgrade/`). After a delivery, set `OLD` in
  `build.sh` to the delivered commit and adapt `old_shop.dart.txt` to it

Do not substitute SonarQube for any of these gates.

---

## How to Run the Full Baseline Check Suite

```bash
# 1. Static analysis
flutter analyze --fatal-infos

# 2. Full test suite
flutter test

# 3. Web release build
flutter build web --release -t lib/main_web.dart

# 4. Windows release build
flutter build windows --release   # run from frontend/

# 5. Android release build
flutter build apk --release       # run from frontend/

# 6. Edge function typecheck (Deno, from repo root or backend/supabase/functions/)
deno check backend/supabase/functions/pos-api/index.ts
deno check backend/supabase/functions/sync/index.ts
deno check backend/supabase/functions/licensing/index.ts

# 7. Edge function format check
deno fmt --check backend/supabase/functions

# 8. Edge function behaviour tests (in-memory mock DB, no credentials needed)
deno test --allow-env --allow-read backend/supabase/functions/licensing/tests/
deno test --allow-env --allow-read backend/supabase/functions/pos-api/tests/
deno test --allow-env --allow-read backend/supabase/functions/sync/tests/

The Edge Functions are Deno code; the IDE's TypeScript server does not
understand `jsr:`/`https://` imports or the `Deno` global. The editor-only
`backend/supabase/functions/tsconfig.json` + `deno_shim.d.ts` silence those
false positives — they change nothing at deploy time (Deno ignores them).

# 9. PostgreSQL cold replay + POS inventory SQL gates (scratch database only)
bash backend/supabase/scripts/replay_migrations.sh
psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/pos_inventory/pos_inventory_integrity_test.sql
bash backend/supabase/tests/pos_inventory/concurrency.sh
```

All checks must pass before considering a task complete. Any failure blocks progression.

---

## Graphify Quick Start

```bash
# If graphify-out/graph.json doesn't exist yet:
graphify .

# Query the knowledge graph:
graphify query "How does user authentication work?"

# Incremental update after code changes:
graphify update .

# Skip viz, just get report + JSON:
graphify . --no-viz
```

---

## Code Conventions

- **No new shims after 6.7** (M-24 gate from risk register)
- **Web graph must be free of sqflite/dart:io/path_provider/LocalDatabase** (F-1 gate)
- **Single source of truth for server schema:** `backend/supabase/migrations/` (21 forward-only timestamped files)
- **One `schemaVersion = 45` definition only** — in `backend/dart/pos_local_engine/lib/src/database/local_database.dart`
- **No core → features model imports** (layering violation gate)
- **Transaction inventory must remain 38** (M-07 gate)
- **pos_cloud_engine has no Flutter/sqflite/io imports** — verified by architecture test
- **Error output format:** `{ ok: true, ...data }` or `{ ok: false, error: string }`
- **JWT:** `{ sub, cid, role, tv, exp }` with HMAC-SHA256 signature, 10-year TTL, revocation via `token_version` bump
- **Password hashing:** PBKDF2-HMAC-SHA256, 210k iterations, per-user 16-byte salt, stored as `"<iterations>$<base64_hash>"`
- **Ed25519 licensing:** Build-time public key injection; v1/v2 payload formats; license signing seed stored outside repo
- **Demo account:** Permanent "demo" CASHIER account, never deactivatable, per-shop random password
- **Phone number format:** Ethiopian mobile numbers in canonical form `0[79] + 8 digits`
- **Transactional outbox:** Every business write enqueues `sync_outbox` row in same transaction
- **Sync gateway:** License-gated (Ed25519 v2 license as credential); Phase 18 feature

---

## Troubleshooting

| Problem | Solution |
| --- | --- |
| `flutter analyze` fails | Check for infos (not errors); fix analysis options if needed |
| `flutter test` skip persists | Check for integration tests requiring live Supabase credentials |
| Web build fails | Verify `lib/main_web.dart` entry point; check for `dart:io`/`sqflite` in web graph |
| Windows build fails | Ensure build tools; check `tools/build_release.ps1` output |
| Edge function TS errors | Run `deno check` on each entry point under `backend/supabase/functions/` |
| Schema version confusion | Actual: `LocalDatabase.schemaVersion = 45` in `backend/dart/pos_local_engine`; docs updated to match |

---

## End of Guide
