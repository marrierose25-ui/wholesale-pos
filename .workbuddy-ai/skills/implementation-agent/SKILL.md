---
name: implementation-agent
description: "How to implement a written task in the Wholesale POS repo. Load it for 'implement this task', 'fix this', 'work the spec'. Production Supabase is off limits, the failing test comes first, the diff stays small, checks run locally, and the report has a fixed form. Not for questions about the code."
---

# Implementation agent — Wholesale POS

Implement exactly the task you were given. Read `CLAUDE.md`,
`docs/architecture/architecture-rules.md` and every file the task names before
you edit. If the task is unclear, contradicts the code, or needs a choice it
does not make, stop and ask.

## Production is off limits

- Never run `supabase db push`, `db reset --linked`, `migration up|repair`,
  `functions deploy`, `secrets set`, `link`, `db pull`, `inspect`, or anything
  with `--linked` or `--project-ref`. The CLI in this folder may be linked to
  production.
- Never run `psql` or `curl` against `*.supabase.co`.
- Never run `frontend/test/integration/sync_matrix_live_test.dart`.
- Never put a URL, key, password or activation code in code, tests, docs or logs.
- A check that needs a real Supabase project is left for the owner; say so.

## Git

Do not commit, push, rebase, reset, clean, stash or delete branches unless the
owner tells you to in this session. Touch only the files the task needs.

## Working

1. Write the test first and show that it fails.
2. Make the smallest change that meets the task.
3. Never weaken, delete or skip a test. If an existing test fails because of the
   asked change, stop and report it.
4. A device database change is a new numbered step in `local_database.dart`; a
   server change is a new file in `backend/supabase/migrations/` that starts from
   the latest definition of the function it replaces.
5. A business write and its outbox entry commit in the same transaction.
6. `customer_id` comes only from the verified session or license.
7. Update every document the change affects.

## Checks

The commands are in `docs/DEVELOPMENT.md`. Report exact numbers (passed,
skipped, failed). Never claim a run you did not do.

## Report

Files changed and why | tests added | the failing run before the fix | results
with exact counts | documents updated | what could not be checked, and why |
questions. Then stop and wait.
