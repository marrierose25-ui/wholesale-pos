# Verification history

The latest result of every check. Replace a line when the check runs again;
git history has the older ones.

## Part 2, the rest (Settings on the web, backup progress, missing tests) — 2026-12-30

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `flutter analyze --no-pub --fatal-infos` in `frontend/` | no issues |
| Flutter suite, part 1 | `flutter test --no-pub test/core` | 1,056 passed, 7 failed under four parallel runs; the failing backup and database files rerun alone: `test/core/backup` + `test/core/database` 37 passed, 0 failed |
| Flutter suite, part 2 | `flutter test --no-pub` features a–p | 194 passed, 0 failed |
| Flutter suite, part 3 | `flutter test --no-pub` features r–z and single files | 618 passed, 0 failed |
| Flutter suite, part 4 | `flutter test --no-pub` the rest (live and two-devices skipped) | 38 passed, 1 skipped, 0 failed |
| Chrome number tests | `flutter test --no-pub --platform chrome` on unzip, quantity box and money edges | not run: Chrome stalled on the CanvasKit fetch in this environment (3-minute timeout) |
| Edge Functions | `deno fmt --check` (72 files), `deno check` pos-api/sync/licensing, `deno test` | clean; **210 passed, 0 failed** |
| Web build | `flutter build web --release -t lib/main_web.dart` | built |

## Part 1 (undo give, thrown away records, warnings, audit log) — 2026-12-30

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `flutter analyze --fatal-infos`; `dart analyze` in all four packages | no issues |
| Flutter suite | `flutter test` | 1,894 passed, 3 skipped, 0 failed, with pull request 19 joined |
| Dart packages | `dart test` | pos_core 97, pos_contracts 1 passed |
| Edge Functions | `deno check`, `deno fmt --check`, `deno test` | clean, 202 passed, 0 failed |
| Server database | `run_sql_suites.sh` | 43 of 43 passed |
| Two devices and break-in | `tests/two_devices/run.sh` | passed |
| Random shop | `SEED=<n> tests/two_devices/run.sh`, 400 steps | seeds 1, 3, 63 here and 63, 71, 73 in CI: 0 problems; carton sizes now change while devices are offline |
| Web build | `flutter build web --release -t lib/main_web.dart` | built |
| Not run | browser number tests (no browser), Windows build (not a Windows computer), `graphify update` (not installed) | |

## Before Part 1 — 2026-12-29

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `flutter analyze --fatal-infos` | no issues |
| Flutter suite | `flutter test` | **1,780 passed, 3 skipped, 0 failed**; the 3 need a server, two of them are the two rows below |
| Numbers in a real browser | `flutter test --platform chrome` on quantity box, money, amounts and dates | **27 passed, 0 failed** |
| Web app with answers cut on purpose | the release build in Chromium, phone and 1280 wide, on the real `pos-api` and a local database | each sale, faktur, payment and item counted once; every page opened as owner and worker without an error |
| Dart packages | `dart analyze` in all four; `dart test` | no issues; pos_core **95**, pos_contracts **1** passed |
| Edge Functions | `deno check`, `deno fmt --check`, `deno test` | clean, **193 passed, 0 failed** |
| Server database | `run_sql_suites.sh` | **37 of 37 passed** |
| Two devices and break-in | `tests/two_devices/run.sh` | passed; 4,189 break-in tries, 0 got through |
| Random shop | `SEED=<n> tests/two_devices/run.sh`, 400 steps | 44 different shops on 2026-12-28; with two banks in a sale and the owner's answers on Salesman payments 6 shops (5, 63, 71, 201, 202, 203): 0 differences between devices, lists, stock, sales and refunds |
| Random presses | `whole_app_test.dart` in the test engine, 320x640, 360x740, 412x915 and 1366x768, turned with and without keyboard | 4 runs of 500 presses passed |
| Turning the phone | random presses on the Transfer page, turned about every fifth press, with the keyboard and the copy menu | 21 runs, about 7,700 presses: no error of the app; one 0.4 pixel overflow inside Flutter's own date window |
| Web build | `flutter build web --release -t lib/main_web.dart` | built |
| Android 7's SQLite | the Flutter suite on SQLite 3.9.1 | 1,719 passed; `schema_test.dart` differs in one index on purpose (Android 7 refuses `LOWER` there), `deploy_web_guard_test.dart` needs the whole repository and passed above |

The Android emulators, the Windows program and killing the app while it sells
run in CI (`.github/workflows/ci.yml`) on every push.

## Measured on 2026-12-26 before the database became version 1

The tables are the same, so these still say what to expect.

| Check | Result |
| --- | --- |
| Start with 3 years of sales (42,000) | 4.5 s; Warehouse 0.85 s, Faktur 0.4 s |
| New device after 3 years | all rows in 888 s, the sales after about 200 s |
| 10 devices with 3 years | an action at most 2.6 s, a sync 3.1 s (middle), all on one 4-core machine |
| Long run | 900 sales and 9,000 page visits, memory 446 to 479 MB |
| Full storage | the sale is refused, nothing half saved, the app opens |
| Wrong date, 400 days | 0 differences between the devices |

## Not verified

- A live or staging server: `20261226000000_schema.sql` and the functions are
  not applied anywhere.
- The browser version on a real iPhone (full screen, typing, printing); it was seen
  in Chromium at iPhone sizes only.
- A real tablet, a receipt printer, a real Google account for the Drive backup.
