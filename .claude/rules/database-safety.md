# Database Safety

Authoritative source: `docs/DATABASE.md`,
`docs/architecture/database-migration-log.md`,
`docs/architecture/database-risk-register.md`, and
`backend/dart/pos_local_engine/lib/src/database/local_database.dart`.

## Rules

- `LocalDatabase.schemaVersion` in `local_database.dart` is the ONLY schema
  version definition. It is **34** on `main` (unmerged
  `feature/pos-credit-multiunit` raises it further). Read the constant; never
  trust a number quoted in a doc, including this one.
- Schema changes happen exclusively through a new `if (oldVersion < N)` step in
  `_onUpgrade`, bumping `schemaVersion` by exactly one, with `_onCreate`
  producing the same final shape. Steps must be guarded (`PRAGMA table_info` /
  `IF NOT EXISTS`) and data-preserving: a table rebuild (as in v32 and v34) must
  copy every existing row. The whole upgrade runs in one transaction and rolls
  back cleanly if any step throws.
- Before any upgrade the database file is copied to `<path>.bak`
  (`LocalDatabase.backupSuffix`). Do not remove or reorder that step.
- Never edit an applied migration step or an applied Supabase migration; add a
  new versioned step.
- Server schema changes go only in `backend/supabase/migrations/` — never in
  `docs/*.sql` or ad-hoc queries.
- A schema bump must also update, in the same change: the version list in
  `docs/DATABASE.md`, a `fresh_v<N>.json` snapshot under
  `frontend/test/fixtures/database/snapshots/`, and the backup round-trip
  (`DataExporter`/`DataImporter`) for any new business table.
- Backup/export (`DataExporter`/`DataImporter` in `pos_local_engine`) accepts
  backups from schema 6 through the current `schemaVersion`; restore writes a
  recovery snapshot first and runs `PRAGMA foreign_key_check` before commit.
- Tests proving this live in `frontend/test/core/database/` with real fixture
  databases under `frontend/test/fixtures/database/` — extend them, don't
  bypass them. Genuine upgrade fixtures currently stop at v24; v25+ are
  covered by fresh-schema snapshots only.

## Known limitations (documented, do not silently "fix")

- A database whose `user_version` is NEWER than `schemaVersion` is refused on
  open (`UnsupportedDatabaseVersionException` via `onDowngrade`) — never
  stamped down, never migrated. The `.bak` copy is still taken first.
- JSON restore intentionally strips licensing/activation secrets
  (`license_code`, `activation_code`, device UUIDs) — the device must
  re-activate. This is Rule S3, by design; it must stay documented for users.
- Procurement tables (`suppliers`, `purchase_orders`, `purchase_order_lines`,
  `purchase_receipts`, `purchase_receipt_lines`, v32) are not in the JSON
  backup yet (see `docs/architecture/feature-ownership.md`). Every historical
  version from v2 upward now upgrades; the old "pre-v6 cannot upgrade"
  limitation was fixed and no longer applies.
