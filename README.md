# Wholesale POS

A point of sale for a wholesale shop, built with Flutter. One codebase, two
shapes:

- **Windows and Android** keep the whole shop in a SQLite database on the
  device. They sell without internet and share their changes when there is one.
- **The browser (PWA)** shows the same pages and talks to the `pos-api`
  function. It keeps no data of its own.

## What is in it

POS (cash, bank, loan, mixed), Faktur, goods left for later (ቀሪ እቃ),
Warehouse, Inventory with units inside units, Purchased, Register, Customers,
Salesman, Reports and Dashboard, Users with a tick per page, Audit log,
printing, backup and restore.

## Where things are

| Folder | What it holds |
| --- | --- |
| `frontend/` | The Flutter app. `lib/main.dart` starts Windows and Android, `lib/main_web.dart` the browser; both show `lib/app_shell.dart`. |
| `backend/dart/` | `pos_core` (the shop's words and rules), `pos_contracts` (interfaces), `pos_local_engine` (SQLite), `pos_cloud_engine` (server calls and sync). |
| `backend/supabase/` | The server: `functions/` (`pos-api`, `sync`, `licensing`), `migrations/` (its database), `tests/`. |
| `docs/` | How it works today. |

## Start it

```powershell
cd frontend
flutter pub get
flutter run -d windows --dart-define=WHOLESALE_POS_DEV_UNLICENSED=true
```

The first start asks for an owner account. The define skips the license and is
for development only (`docs/LICENSING.md`).

## Documents

| | |
| --- | --- |
| [Development](docs/DEVELOPMENT.md) | Build, test, server and release commands |
| [Architecture rules](docs/architecture/architecture-rules.md) | What every change must keep |
| [Feature ownership](docs/architecture/feature-ownership.md) | Which code owns which table and page |
| [Device database](docs/DATABASE.md) | Tables, backup and restore |
| [Sync](docs/CLOUD_SYNC.md) | How devices share their changes |
| [Server API](docs/api/README.md) | Every action and its answer |
| [Licensing](docs/LICENSING.md) and [a new shop](docs/NEW_SHOP.md) | Codes, keys, devices |
| [User guide](docs/USER_GUIDE.md) | For the people in the shop |
| [Keeping it running](docs/RUNBOOK.md) | For the owner of the code and the server: what to look at, and known limits |
| [Demo](docs/demo/CLIENT_DEMO.md) | The app a client tries first |
