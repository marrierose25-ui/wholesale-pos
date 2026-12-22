# Wholesale POS — Full Application Demo Guide

This document accompanies the **full-app client demo** built from `main`
(commit `4c56066`, the Inventory + Purchasing redesign merge). It is a
stable, isolated build for client evaluation — not a production release.

## What this build is

- **Android APK** `Wholesale_POS_Full_Demo.apk` with package ID
  `com.umer.wholesale_pos_demo` and launcher label **Wholesale POS DEMO**.
  It installs **alongside** the production app — it cannot replace or update
  an existing shop installation.
- **Fully offline.** No cloud account, no sync, no license activation. All
  data stays on the device.
- It is the **complete application** — every module, screen and workflow that
  exists in the current build: Dashboard, POS, Inventory (new UI),
  Purchasing (direct purchases), Register/Shifts, Finance, Warehouse
  Picklists, Users, Reports, Audit Log and Settings.

## First-run setup (2 minutes)

1. Install the APK on the test device.
2. Open **Wholesale POS DEMO** → first-owner setup.
   - Username: any valid phone number, e.g. `0703000000`.
   - Password: at least 12 characters — **write it down; it becomes the
     owner login for the seeded demo account** (see step 3).
3. Go to **Settings → Data → Restore backup** and pick
   `demo_seed.json` (copy it to the device first — e.g. via USB, Drive, or
   "Send to" share into the app's documents folder).
4. The app signs you out. Sign in with:
   - Username: **`0912000001`**
   - Password: **the password you created in step 2**

   The seeded owner account inherits whatever password you set during setup.
   (`demo_seed.json` never contains passwords.)

## Demo accounts

| Account | Username | Password | Notes |
| --- | --- | --- | --- |
| Owner (seeded) | `0912000001` | the one you set at setup | Full access |
| Cashier (seeded) | `0900000002` | locked | Owner resets it via Users → reset password to try staff permissions (`pos`, `register`, `reports`, `history`) |
| Stock clerk (seeded) | `0900000003` | locked | Narrower ticks (`inventory`, `warehouse`) — good for demonstrating permission gating |
| `demo` training account | `demo` | per-install secret | Created by the app itself; excluded from reports |

## Seeded data (what the client will see)

- **2 stores** — `Main Store` (POS direct deduction enabled) and
  `Branch Store` (stock held but not POS-deductible; use Transfers to move it).
- **13 products** across categories (Staples / Household / Personal Care /
  Dairy / Snacks) with cost/sell prices, descriptions, one inactive item, and
  stock in both stores.
- **3 suppliers** and seeded purchase orders in several states (kept in the
  data for sync coverage; the Purchased screen does not show them).
- **2 direct purchases** (the New Purchase flow) — one CASH, one BANK —
  visible in Purchased history and feeding buying-price averages.
- **Stock operations** — 2 posted transfers to Branch Store, 1 posted
  adjustment (damaged goods), 1 posted stocktake with a small variance.
- **Finance** — 3 people (supplier, transport, utilities) with entries across
  the demo week; all completed except one pending entry.
- **Warehouse picklists** — 3 lists (partial, untouched, completed) with 2
  saved customers.
- **Register & sales** — 6 closed trading days plus **today's shift still
  OPEN** (₦50,000 float): ~21 sales across CASH / BANK / LOAN, header and
  line discounts, a manual "Delivery fee" line, cash deposits/expenses, and
  one **VOIDED** sale showing stock restoration. Sales are dated across the
  past week so dashboard, reports and sales history show realistic trends.

## Completed features to test

- **Dashboard** — totals update live as you sell; reflects the seeded week.
- **POS** — product search/select, quantities, negotiated prices, cart,
  discounts, CASH/BANK/LOAN payment, change calculation, receipt history,
  stock deduction (Main Store only).
- **Voids** — owner void from sale details; stock is restored.
- **Register** — today's shift is open; record sales, cash deposit/
  withdrawal/expense, close shift and check expected-vs-counted.
- **Inventory** — card list, store filters, categories, item detail
  (General / P&L / Sold Items, date filter), add/edit wizard, buying-price
  = purchases average, selling price = catalog price.
- **Purchased** — date filters, purchase cards, preview modal; **New
  Purchase** single-screen form (this is the only purchase-entry flow in
  this build).
- **Stock operations** — adjustments, transfers, stocktakes.
- **Finance** — people, entries (add/edit/complete), totals.
- **Warehouse** — picklists in PENDING / PARTIAL / COMPLETED, item ticking,
  customer directory.
- **Users** — create/edit staff, feature ticks, reset passwords, demo-user
  handling.
- **Reports & Audit** — sales/stock/finance reports over the seeded week;
  audit log shows every seeded action.
- **Settings** — theme, data export/restore (the reset path below).

## Known limitations (by design for this demo)

- **Sales returns/refunds are NOT in this build** — that work is still in
  development.
- Supplier payments, purchase returns, customer credit: not implemented.
- Purchase-order / supplier / receipt **management** screens were removed in
  the Inventory redesign, and since 2026-12-13 the Purchased screen lists
  direct purchases only (owner decision); purchasing happens through **New
  Purchase**.
- No barcode scanning, no cloud sync, no multi-device.
- BANK/LOAN sales and finance entries are records only — the app does not
  move bank money.
- Staff accounts are locked until the owner resets their passwords.
- Shifts are stamped "today" even though their sales are dated across the
  past week (the repository owns shift timestamps); sales history and
  reports group correctly by sale date.
- Product photos are not seeded (text/cost/stock data only).

## Reset procedure — "Reset Demo Data"

Demo data is disposable. To restore the original sample dataset:

1. **Settings → Data → Restore backup** → pick `demo_seed.json` again. This
   replaces all business data with the seed (a recovery copy of the current
   data is saved automatically first).
2. To wipe completely: uninstall the app and reinstall the APK, then repeat
   first-run setup + restore.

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

```
cd frontend
powershell -File tools\build_demo.ps1 apk
```

Produces `build\app\outputs\flutter-apk\app-release.apk` and copies it to
`demo_app\dist\Wholesale_POS_Full_Demo.apk`. The script temporarily patches
the Android application ID and label for the build, then restores the
production config — no demo identity is left in the tree.
