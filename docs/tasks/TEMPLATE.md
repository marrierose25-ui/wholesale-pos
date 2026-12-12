# TASK-XX — <short title>

- **Phase / order:** <e.g. Phase 16, step 2 of 4>
- **Depends on:** <task ids or "none">
- **Branch:** `feature/pos-credit-multiunit`
- **Red test possible:** yes / no — <why not, if no>

## Goal

<One paragraph. What is true after this task that is not true now. No solution
design here — that is the next section.>

## Exact files to change

| File | What changes |
| --- | --- |
| `frontend/...` | ... |
| `backend/supabase/migrations/YYYYMMDDHHMMSS_name.sql` | ... |

Files not listed here must not be touched unless required to compile; any such
file must be reported.

## Implementation notes

- SQLite migration step number (if any): <N> — guarded with <PRAGMA table_info /
  sqlite_master check>
- Server function to `CREATE OR REPLACE` from its latest definition in
  <migration file>: <`pos_sync_apply` | `pos_sync_apply_inventory_base` | n/a>
- Outbox: <which write path appends the outbox row, in which transaction>
- Tenant isolation: <where `customer_id` comes from>

## Tests to add (write these first, show them failing)

1. `<test file path>` — <what it asserts, and what it asserts that fails today>

## Acceptance criteria

- [ ] <observable, checkable statement>
- [ ] `flutter analyze --fatal-infos` exits 0
- [ ] full `flutter test` passes; exact counts reported
- [ ] <doc updated> in the same task

## Out of scope

<Things a reader might assume are included but are not.>

## Open questions for the owner

<Only if the architect left something undecided — the implementation agent must
stop rather than choose.>
