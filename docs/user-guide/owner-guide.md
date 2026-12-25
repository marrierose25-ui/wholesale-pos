# Owner Guide — Wholesale POS

## Dashboard Overview

The dashboard shows today's KPIs: total sales, gross margin, number of transactions, and shift status. Tap any card to drill in.

## Managing Users

### Settings → Users

Actions available to Owners only:

- **Add user** — create a new cashier or staff member.
- **Edit permissions** — toggle access to Register, Finance, Warehouse, Reports, Users.
- **Deactivate** — remove access without deleting history.
- **Reset password** — send a one-time link.
- **View audit log** — see every login, permission change, and financial action.

### Permission Matrix

| Role | POS | Register | Finance | Warehouse | Reports | Users |
| ------ | ----- | ---------- | --------- | ----------- | --------- | ------- |
| Owner | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Manager | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ |
| Cashier | ✅ | ✅ | ❌ | ❌ | ❌ | ❌ |
| Finance | ✅ | ❌ | ✅ | ❌ | ✅ | ❌ |
| Warehouse | ✅ | ❌ | ❌ | ✅ | ❌ | ❌ |

## Viewing Reports

**Reports** tab gives:

- **Sales summary** — daily, weekly, monthly totals with trend lines.
- **Product performance** — top-selling SKUs, low-stock alerts.
- **Audit trail** — who did what and when (read-only).

Use the date-range picker at the top-right. Export to CSV for external analysis.

## Configuring Sync

### Settings → Sync

- **Push interval** — defaults to 3 seconds when online; adaptive backoff up to 60 s during instability.
- **Pull interval** — same adaptive logic applies.
- **Force sync now** — drains the outbox immediately.
- **Disconnected** — all operations work offline; changes queue until connectivity returns.

## Licensing & Device Management

### Settings → Devices

Each activated device appears here with its fingerprint (platform + hardware ID). To transfer a license to a new machine:

1. On the old device: **Settings → License → Transfer** (requires owner auth).
2. On the new device: enter the activation code received via email/SMS.

Expired licenses show a warning banner. Contact support before expiry to avoid service interruption.

## Data Backup & Restore

### Settings → Data

- **Export** — creates a JSON snapshot of all business data. Credentials (password hashes) and sync cursors are stripped automatically.
- **Import** — restores from a previously exported file. A backup is created before the import begins.

> **Warning:** Import overwrites all existing data for the selected tables. Always export first if you might need to recover.

## Troubleshooting Quick Reference

| Symptom | Likely Cause | Fix |
| --------- | ------------- | ----- |
| "Invalid activation code" | Code mistyped or already used | Re-check email; codes are single-use |
| Sync stuck on "connecting…" | Firewall blocking outbound HTTPS | Allow `*.supabase.co` or configure custom gateway URL |
| Can't add a second cashier | Already at seat limit | Upgrade license tier or deactivate unused seats |
| Missing products after restore | Export was older than current catalog | Re-export from source system, re-import |

For deeper help, see [Troubleshooting](troubleshooting.md).

## Printing and monthly reports

- A4 documents print from Windows and Android/browser, and can be saved as PDF:
  bulk orders, sale receipts, pickup slips, purchases, register close
  summaries, customer credit statements, every history/report table, and a
  monthly report (Reports screen, owner or cost-permitted users).
- Set the optional shop header (name, phone, address, TIN, logo) once in
  Settings → Shop details. Only the owner can change it.
- Prints show final prices only: no list price, discount line or cost. Cost and
  profit columns appear in report prints only for users allowed to see costs.
- Profit starts on the date cost tracking began (the ship date of this
  feature); sales before that carry no profit figure. Workers' price on bulk
  orders is collected outside the app and is never part of profit.

## Salesman

For loads you sell that are not in the shop's own stock.

1. **Salesman > New item**: name, unit, how many, bought price and selling
   price. The same name again starts a new load ("sugar 2").
2. Open the item and **sell** to a customer. A new customer name is added.
3. **Release** the sale. It then shows in **Warehouse > Salesman**, where the
   warehouse worker gives it or prints the list.
4. **Record the payment**, cash or bank, and save it to history when all is
   given and paid.

Only an owner sees the bought price and the profit. Give a worker the
"Salesman" tick to let them add sales. This money is not in the shop's
Register, Reports or Dashboard; it has its own Dashboard inside Salesman.

## On a phone

The four pages you use most are at the bottom; everything else is under
**More**. The main button of a page is at the bottom of the screen. In a sale,
search and pick an item, type the quantity and press **Done**; tap a line to
change or remove it.
