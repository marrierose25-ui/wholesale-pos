# Demo app

The whole app without a server: no license, no sync, everything stays on the
device. It has its own name and place, so it never touches the real app.

| File | For |
| --- | --- |
| `demo_app/dist/Wholesale_POS_Full_Demo.apk` | Android, package `com.umer.wholesale_pos_demo` |
| `demo_app/dist/Wholesale_POS_Windows_Demo.zip` | Windows: unzip and start `wholesale_pos_demo.exe` |

Cloud sync and **My devices** do nothing in it, because they need the server.

## Start

1. Install and open it. Type a phone number and a password of at least 12
   characters: that is the owner.
2. Use it empty, or load the sample shop: **Settings > Restore Data (Import)**,
   pick `demo_seed.json`, close the app and open it again.
3. After the sample shop, sign in with `0912000001` and the password from step 1.
   The two sample workers need a new password first (**Users**).

The sample shop has 2 stores, 13 items, a week of sales, purchases, stock
operations and warehouse lists. It has no faktur, city or Salesman item.

## Start again

Restore `demo_seed.json` once more, or remove the app with its data and install
it again. A demo made from another version of the database can not be opened or
restored: remove it first. On Windows its data is in the app data folder of the
demo, not next to the program.

## Regenerating the seed file

`docs/demo/demo_seed.json` is generated, not hand-written. To rebuild it
after schema or seed changes:

```bash
cd frontend
UPDATE_DEMO_SEED=1 flutter test test/tools/generate_demo_seed_test.dart
```

PowerShell:

```powershell
cd frontend
$env:UPDATE_DEMO_SEED="1"; flutter test test/tools/generate_demo_seed_test.dart; Remove-Item Env:UPDATE_DEMO_SEED
```

The test also verifies a full restore round-trip onto a fresh install,
including the cross-device credential hand-off.

## Build

From `frontend/`, on Windows:

```
powershell -File tools\build_demo.ps1 apk
powershell -File tools\build_demo.ps1 windows
```

The script changes the app's id and name for the build and puts them back.
