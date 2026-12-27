# Documentation

Authoritative sources: `docs/` (see `docs/DEVELOPMENT.md` for the map).

## Rules

- Every change updates every affected document in the same change — code,
  schema, API, or behavior docs included. A feature is not complete with
  stale docs.
- `backend/supabase/migrations/` is the ONLY authoritative server schema;
  docs must point readers there, never to ad-hoc SQL files.
- `docs/DATABASE.md` names the current `schemaVersion`; `docs/DEVELOPMENT.md`
  the real `frontend/` + `backend/` layout.
- `docs/architecture/verification-history.md` holds the latest results of every
  check (commands + exact numbers). Replace them, never invent them.
- User-facing limitations (e.g. restore requires re-activation; restore
  must be followed by reopening the app) must be documented where users will see them.
- Documents describe the app as it is now. Delete finished plans, audits and
  reports instead of keeping them; git history has them.

## Pointers

- Architecture rules: `docs/architecture/architecture-rules.md`
- Feature/table ownership: `docs/architecture/feature-ownership.md`
- DB schema & backup/restore: `docs/DATABASE.md`
- Sync protocol: `docs/CLOUD_SYNC.md`
- Licensing: `docs/LICENSING.md`
- API contracts: `docs/api/`
- Verification log: `docs/architecture/verification-history.md`
