# Database Safety

Authoritative source: `docs/DATABASE.md`,
`docs/architecture/database-migration-log.md`,
`docs/architecture/database-risk-register.md`, and
`backend/dart/pos_local_engine/lib/src/database/local_database.dart`.

## Rules

- `LocalDatabase.schemaVersion = 52` is the ONLY schema version definition.
- Schema changes happen exclusively through `_onUpgrade` migrations in
  `local_database.dart` — additive, guarded (`PRAGMA table_info` checks), and
  atomic (the whole upgrade runs in one transaction and rolls back cleanly).
- Never edit an applied migration; add a new versioned step.
- Server schema changes go only in `backend/supabase/migrations/` — never in
  ad-hoc SQL files or ad-hoc queries.
- Backup/export (`DataExporter`/`DataImporter` in `pos_local_engine`) must keep
  working across versions; restore writes a recovery snapshot first and runs
  `PRAGMA foreign_key_check` before commit.
- Tests proving this live in `frontend/test/core/database/` with real fixture
  databases under `frontend/test/fixtures/database/` — extend them, don't
  bypass them.
- Whenever `schemaVersion` changes, refresh the demo seed:
  `UPDATE_DEMO_SEED=1 flutter test test/tools/generate_demo_seed_test.dart`
  (PowerShell: `$env:UPDATE_DEMO_SEED="1"; flutter test test/tools/generate_demo_seed_test.dart; Remove-Item Env:UPDATE_DEMO_SEED`)
  and keep the regenerated `docs/demo/demo_seed.json` in the same diff.

## Known limitations (documented, do not silently "fix")

- A database whose `user_version` is NEWER than `schemaVersion` is refused on
  open (`UnsupportedDatabaseVersionException` via `onDowngrade`) — never
  stamped down, never migrated. The `.bak` copy is still taken first.
- JSON restore intentionally strips licensing/activation secrets
  (`license_code`, `activation_code`, device UUIDs) — the device must
  re-activate. This is Rule S3, by design; it must stay documented for users.
