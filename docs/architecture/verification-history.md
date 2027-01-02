# Verification history

The latest result of every check. Replace a line when the check runs again;
git history has the older ones.

## Long-term reliability — 2027-01-02

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `flutter analyze --no-pub --fatal-infos` in `frontend/`; `dart analyze` in all four packages | no issues |
| Flutter suite | `flutter test --no-pub` in `frontend/` | 2,194 passed, 6 skipped, 0 failed |
| Dart packages | `dart test` | pos_core 97, pos_contracts 1 passed |
| Edge Functions | `deno fmt --check` (79 files), `deno check`, `deno test` | clean, 337 passed, 0 failed |
| Server database | `run_sql_suites.sh` | 52 of 52 passed |
| Random shop, a third of the amounts fractions | `SEED=<n> tests/two_devices/run.sh`, 400 steps | 63, 71, 73, 103, 107, 309, 500 to 508: 0 problems. About 70 shops before them found the mistakes fixed in this change. |
| Not run here | the browser number tests, the Windows and Android builds (CI runs them), the release web build, `graphify update` (not installed) | |

## Workers' price recorded when a faktur is finished — 2027-01-01

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `flutter analyze --no-pub --fatal-infos` in `frontend/` | no issues |
| Flutter suite | `flutter test --no-pub` in `frontend/` | 2,155 passed, 6 skipped, 1 failed: it still expected pay at each Give; changed to the new rule, its file then passed |
| Dart packages | `dart test` | pos_core 97, pos_contracts 1 passed |
| Edge Functions | `deno fmt --check`, `deno check`, `deno test` | clean, 332 passed, 0 failed |
| Server database | `run_sql_suites.sh` | 49 of 49 passed |
| Not run here | whole shop runs, Windows and Android (CI runs them), `graphify update` (not installed) | |

## Part 2, the rest (Settings on the web, backup progress, missing tests) — 2026-12-31

| Check | Command | Result |
| --- | --- | --- |
| Static analysis | `flutter analyze --no-pub --fatal-infos` in `frontend/` | no issues |
| Flutter suite | `flutter test --no-pub` in `frontend/`, commit 7fab8ea | 1,913 passed, 3 skipped, 0 failed |
| Edge Functions | `deno fmt --check` (72 files), `deno check` pos-api/sync/licensing, `deno test` | clean; 210 passed, 0 failed |
| Web in Chromium | the release build against `two_devices/server.ts` with the filled test shop | all 11 pages, their menus and Settings with backup and add from a file work; no error |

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

## Who may do what (2026-12-31)

SQL suites, Deno tests, Dart packages and the app tests ran on Linux. Not run:
the browser number tests (no Chrome), the two-devices script (no PostgREST),
the Windows build.

## Not verified

- The live server holds the migrations up to `20270102`; whether `20270103` to
  `20270105` are on it was not checked from here. `20270106` and `20270107` are
  not applied.
- The browser version on a real iPhone (full screen, typing, printing); it was seen
  in Chromium at iPhone sizes only.
- A real tablet, a receipt printer, a real Google account for the Drive backup.
