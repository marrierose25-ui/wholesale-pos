# Licensing

**One activation code is one business, with unlimited devices.** The code only
lets a device in. It does not sign a person in and it does not prove who the
owner is.

## How it works

1. The owner pastes the code. The app sends it with the device's fingerprint to
   the `licensing` function.
2. The function registers the device and answers with a signed license:
   `base64url(canonical-json).base64url(Ed25519 signature)`. Canonical means
   UTF-8, compact, keys sorted at every level.
3. The app checks the signature with the public key it was built with, on every
   start, without internet. It never holds the signing key.

A license names the shop (`customer_id`), the code, the device
(`device_fingerprint`) and its dates. The fingerprint is a hash of the
motherboard id on Windows and of an id made at the first start on Android.
Licenses last a year at most and never longer than the code itself.

**It renews itself.** Once an hour the app looks at its license; when that is
30 days old or more it asks for a new one with the stored code
(`DeviceActivation.renewIfDue`). Only a device that was offline for a year
stops, with a warning in the last 30 days; it opens again once it is online.
A device that the owner deactivated gets no new license.

A Windows PC may also use a `license.key` file next to the program (version 1,
made with `generate_license.dart`).

Without the public key in the build, licensing refuses everything and the
activation screen says why.

## Keys

| Key | What it proves | Where it lives |
| --- | --- | --- |
| License seed (Ed25519) | A license is ours | Outside the repository, backed up; and as a secret of the `licensing` function |
| Its public half | | In every build (`WHOLESALE_POS_LICENSE_PUBLIC_KEY`) and as `SYNC_LICENSE_PUBLIC_KEY` for `sync` and `POS_API_LICENSE_PUBLIC_KEY` for `pos-api` |
| Android upload keystore | An APK is an update of our app | `android/key.properties` and the keystore, both ignored by git. Lose it and no update installs over the old app. |

From `frontend/`:

```powershell
dart run tools/setup_keys.dart <private-key-path-outside-project>     # make a pair, once
dart run tools/print_public_key.dart <private-key-path> [license-path]
dart run tools/generate_license.dart <hardware-id-or-> <private-key-path> <output-or->
```

They refuse to write a key inside the repository or over an existing file.

Changing the seed means a new build with the new public key and a new license
for every device: the app trusts one key.

## Server setup, once per project

After the database is built and `licensing` is deployed (`docs/DEVELOPMENT.md`),
set the function secret `LICENSE_SIGNING_SEED_B64URL` to the content of the seed
file. `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY` are there already.

## A new shop

See [NEW_SHOP.md](NEW_SHOP.md).

## A lost or replaced device

The owner does it in **Settings > My devices**, signed in online:

- **Deactivate** the lost one. It can not sync from then on, and the code does
  not let it in again.
- **Reactivate** brings back one that turned up.
- On the new device paste the same code.

If the owner has no device left, delete the row in `device_registrations` in the
Supabase dashboard and let them activate again.

## The browser

It asks for the code once and keeps it in the browser's storage. **Forget this
shop** on the sign-in page removes it. The code alone signs nobody in.

## What the server checks

- `anon` and `authenticated` can open no table and run no function. Only the
  functions, with the service key, reach the database.
- `register_device` decides under a lock, so a code that is being revoked can
  not let a device in at the same moment. A deactivated device stays out until
  the owner brings it back.
- `sync` checks on every request: signature, date, that the code is not revoked,
  and that the device is still registered. The shop comes from the license.
- Device lists show masked fingerprints only, and a device can not deactivate
  itself.
- An owner signed in in a browser (no device license) can deactivate any device
  of the shop; the shop and ownership come from the session.
- Activation, sign-in and code checks are counted in the database
  (`rate_limit_hit`), by hashes, never by raw codes or names.

## What it can not do

- **A license can be copied.** It says which device it was made for, but the
  device never proves it. Whoever copies a license and its database can also try
  passwords offline, because the password hashes are on every device (that is
  how sign-in works without internet). Deactivating the device stops the copy at
  the next sync. Shops never see each other's data either way.
- **An offline device keeps working** until its license ends, also after a
  revoke.
- **An actor grant** shows that this person's password was right on this device,
  not that they are still standing there. It ends with a new password, a
  deactivated account or its date.

## Working without a license

`--dart-define=WHOLESALE_POS_DEV_UNLICENSED=true` skips it, only when the build
has no public key. For development and the demo, never for a shop. Tests bring
their own key.
