# Server database

The only source of the server schema. The Supabase CLI runs every `*.sql` here
in filename order and remembers which ones ran.

- `20261226000000_schema.sql` builds the whole database in an **empty** Supabase
  project. It stops at once when the shop tables are already there.
- `20261229000000_salesman_approval_and_discount.sql`: a worker's Salesman
  payment waits for the owner, Salesman cash in the drawer, the discount of a
  faktur customer, a sale edit with more than one bank. It changes one branch of
  `pos_sync_apply_inventory_base` and the returned payments in
  `pos_sale_edit_apply_base` in place, so take the whole body of these two from
  the database, not from a file.
- Later files change single lines of a few functions in place too
  (`pos_patch_function`). Take the body of any function from the database.
- A change is a new file with a later number, for example
  `20270115000000_add_x.sql`. Never edit a file that has run on the real server.

A project that ran the older, numbered migration files (before this one) can not
take this file: it needs an empty database. The old files are in git under the
tag `before-v1`.

## Rules for a new file

- Tables and functions are closed for `anon` and `authenticated` by default;
  only the Edge Functions (`service_role`) reach them. Do not grant more.
- Functions are `SECURITY DEFINER` with `SET search_path TO ''`.
- `CREATE OR REPLACE FUNCTION` needs the whole current body. Take it from the
  newest file that defines it.
- Check it on a local database (needs PostgreSQL 17, never a real project):
  `bash backend/supabase/scripts/run_sql_suites.sh`

Applying anything to the real project needs the owner's yes first
(`docs/DEVELOPMENT.md`).
