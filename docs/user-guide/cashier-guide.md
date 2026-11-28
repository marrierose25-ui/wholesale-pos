# Cashier Guide — Wholesale POS

## Starting Your Shift

1. Tap the **Register** tab.
2. If no shift is open, you'll see **Open Shift**. Enter your starting cash count (the amount of money physically in the drawer) and tap **Start**.
3. A live timer and running totals appear for the duration of your shift.

> **Tip:** You can open a shift even if the previous one hasn't been closed — the system will auto-close the prior shift with a discrepancy warning.

## Processing a Sale

1. Tap the **+** button on the **Point of Sale** tab.
2. To sell a stocked catalogue item, first pick the store under **Sell from store** — nothing is chosen for you. Then type the product name and tap a suggestion; the name and unit lock to the catalogue item, its price is prefilled (you can still negotiate it), and its stock is shown. Picking no suggestion keeps the line **manual**: name, unit, quantity, and price are all typed freely and no stock is deducted.
3. Enter the quantity and price. The line total updates live.
4. Tap **Next**, choose the payment method (**Cash**, **Bank**, or **Loan** — Loan records the sale on credit), enter a reason/reference, and tap **Complete**.
5. A confirmation shows the receipt number; the Register tab updates with the drawer movement.

## Voiding a Sale

You **cannot** void a sale yourself. Instead:

1. Find the sale in History.
2. Tap **Request Void** and enter a reason.
3. An Owner receives a notification and either approves or rejects.
4. If approved, the sale status changes to `VOIDED` and the shift reconciliation reflects the reversal.

## Ending Your Shift

1. Return to the **Register** tab.
2. Enter the physical cash count in the drawer.
3. The app computes expected vs actual and highlights any variance.
4. Tap **Close Shift**. A summary receipt prints; a duplicate saves to the report log.

> **Cash movement logging:** Before closing, record any cash removed from the drawer (deposit to bank, personal withdrawal) using **Add Movement**. These are subtracted from your closing calculation so variance reflects only true discrepancies.

## Keyboard Shortcuts

| Shortcut | Action |
| ---------- | -------- |
| `F2` | New sale |
| `Esc` | Clear search / go back |
| `F9` | Quick-search product (type then press F9) |
| `Ctrl+F` | Focus search field |

## What You Cannot Do

- View or edit finance entries.
- Access warehouse/picklist screens.
- See other cashiers' transactions outside your own shift.
- Modify user accounts or settings.

These restrictions are enforced client-side and server-side.
