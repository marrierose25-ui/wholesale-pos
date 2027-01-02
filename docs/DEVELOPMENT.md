# Development

Flutter 3.47.7 and Dart 3.13. Commands run from `frontend/` unless said
otherwise.

## Run

```powershell
flutter pub get
flutter run -d windows --dart-define=WHOLESALE_POS_DEV_UNLICENSED=true
```

## Before a change is done

```bash
flutter analyze --fatal-infos
flutter test                                    # about 10 minutes
flutter test --platform chrome test/core/theme/qty_stepper_test.dart test/core/money_edges_test.dart   # the numbers in a real browser
flutter build web --release -t lib/main_web.dart
flutter build windows --release                 # when native code changed
(cd ../backend/dart/<package> && dart analyze && dart test)
```

When the server changed, from the repository root:

```bash
deno fmt --check backend/supabase/functions
deno check backend/supabase/functions/{pos-api,sync,licensing}/index.ts
deno test --allow-env --allow-read backend/supabase/functions/*/tests
PGHOST=127.0.0.1 PGPORT=55432 PGUSER=postgres PGPASSWORD=postgres \
  bash backend/supabase/scripts/run_sql_suites.sh
```

The SQL tests need a throwaway PostgreSQL 17 on this machine: they build the
database new and **erase it**. Never point them at a real project.

CI (`.github/workflows/ci.yml`) runs all of this and also:

- the device database on Android 14, and the whole app on Windows with
  random presses;
- an update of the Android app with data in it, and the app killed again and
  again while it sells (`integration_test/upgrade/`);
- four random shops of browsers, phones and computers that must end with the
  same numbers everywhere (`backend/supabase/tests/two_devices/run.sh`).

## Tests

- They use a real SQLite database and the real repositories, not mocks. Widget
  tests get a `NativeBackend(db: ..., deviceId: ..., users: ...)`.
- `test/architecture_test.dart` holds the layer rules.
- `test/core/database/schema_v4.json` is the picture of the device schema.
  `UPDATE_SCHEMA=1 flutter test test/core/database/schema_test.dart` writes it.
- After a change of the schema or the demo data:
  `UPDATE_DEMO_SEED=1 flutter test test/tools/generate_demo_seed_test.dart`
  (PowerShell: `$env:UPDATE_DEMO_SEED="1"`, the command, then
  `Remove-Item Env:UPDATE_DEMO_SEED`).
- `test/integration/two_devices_local_test.dart` and
  `busy_shop_local_test.dart` are skipped unless `run.sh` starts them. Options:
  `SEED=<number>`, `WEBS=`, `PHONES=`, `PCS=`, `STEPS=`. A third of its amounts
  are fractions down to 0.001. `.github/workflows/whole-shop.yml` runs three new
  seeds every night; the seed of a failed one is in its log, and **Run
  workflow** repeats it.
- `every_amount_test` (app, browser, `pos-api` and database) tries every
  thousandth of a unit; `refund_chain_test.dart` random chains of gives,
  refunds, returns and voids.
- `test/integration/sync_matrix_live_test.dart` writes to a **live** server. It
  needs all six `MATRIX_*` variables and refuses the production project. Use it
  only with a staging project made for it.

## Server

`backend/supabase/migrations/` is the only server schema
([README](../backend/supabase/migrations/README.md)). The functions are Deno
code; `functions/tsconfig.json` and `deno_shim.d.ts` only keep an editor quiet.

Nothing goes to a real project without the owner's yes. Then, for a **new,
empty** project:

1. `supabase db push --remote` builds the database.
2. Set the functions' secrets: `POS_API_JWT_SECRET`, `LICENSE_SIGNING_SEED_B64URL`,
   and the public key twice, as `SYNC_LICENSE_PUBLIC_KEY` and
   `POS_API_LICENSE_PUBLIC_KEY` (`docs/LICENSING.md`).
3. `supabase functions deploy <name> --no-verify-jwt` for `licensing`, `pos-api`
   and `sync`. They check their callers themselves.

The server goes first, the apps after it: an older app must keep working against
a newer server.

`frontend/tools/verify_pos_api.ps1 -Url <url> -ActivationCode <code>` reads from a deployed
`pos-api` to see that it answers.

## Release builds

Always through the script. It bakes in the public key and the addresses; without
them activation and sync do not work. Settings shows the commit it was built
from at the bottom (**Build**).

```powershell
powershell -File tools\build_release.ps1 windows
powershell -File tools\build_release.ps1 apk
powershell -File tools\build_release.ps1 web
powershell -File tools\deploy_web.ps1            # build the browser version and publish it
```

`web/index.html` makes the browser version look like an app on a phone: no zoom
on text boxes, the page up to the screen's edges, the status bar in the colour
of the page header. An iPhone reads the icon and the status bar style only when
the icon is added to the home screen: after a change of these, remove the icon
and add it again.

It refuses to leave a `license.key`, a database or signing files in the output.
A Windows folder must contain `msvcp140.dll`, `vcruntime140.dll` and
`vcruntime140_1.dll`. The demo has its own script (`docs/demo/CLIENT_DEMO.md`).

### Google Drive backup in a build

One Google client serves Windows and Android. Make it once:

1. https://console.cloud.google.com : new project, then enable "Google Drive
   API".
2. "Google Auth Platform": app name, support e-mail, audience External. Under
   Branding give a public home page, privacy page and terms page, with their
   domain under Authorized domains: without them Google keeps "Publish app"
   grey. Under Data access add the scope `.../auth/drive.file`. Then Audience > **Publish
   app** (In production). In "Testing" every connection dies after 7 days.
3. Clients > Create client > type **TVs and Limited Input devices**. Press
   Download JSON.
4. Save that file as `frontend/drive_client.json`. The build scripts read it for
   Windows and Android; git ignores it. Never commit or send it.

## Code map

`graphify update .` from the repository root refreshes the knowledge graph in
`graphify-out/`; `graphify query "<question>"` asks it.
