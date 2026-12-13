# Cashier Guide — Wholesale POS

## Starting Your Shift

1. Tap the **Register** tab.
2. If no shift is open, you'll see **Open Shift**. Enter your starting cash count (the amount of money physically in the drawer) and tap **Start**.
3. A live timer and running totals appear for the duration of your shift.

> **Tip:** You can open a shift even if the previous one hasn't been closed — the system will auto-close the prior shift with a discrepancy warning.

## Processing a Sale

Checkout runs in two steps — **Next** moves from the sale details to payment.

### Step 1 — Sale details

1. Tap the **+** button on the **Point of Sale** tab.
2. Pick the **Selling Store** first — every sale deducts stock from that store only, and nothing can be sold until a store is chosen.
3. Tap **Select Item** on a line, search or browse that store's stocked products, and tap one to add it. The catalogue price is prefilled (you can still negotiate it) and the store's available stock is shown. Add more lines with **Add Item**.
4. Enter the quantity and price on each line. The line total and grand total update live; a quantity above the store's stock blocks posting.
   - **Selling by unit:** if a product has smaller units (e.g. Carton → Pack → Piece), the **Unit** column on the line lets you sell in any of them, biggest first. Each unit can have its own price set in the product wizard; units without one charge a proportional share of the biggest-unit price. The picker shows the price per unit, and the price field re-derives for the unit you pick (a hand-typed price is kept). The stock check follows the chosen unit — selling 1 Carton deducts all the pieces inside it. The sale history keeps the unit you sold in ("2 Carton"), while stock is always counted in the smallest unit and shown as a breakdown ("1 Carton + 3 Piece").
5. Pick a **Customer** — every sale is booked against the customer directory (maintained on the **Customers** tab). **Walk-in Customer** is preselected for anonymous sales; choose a named customer or create a new one on the spot.
6. Tap **Next**.

### Step 2 — Payment

1. Fill in what was actually tendered: **Cash received** and **Bank transfer**. Whatever is left of the total is recorded automatically as **Loan** (customer credit) on the selected customer.
2. Enter a reason/reference and tap **Complete Sale**. A confirmation shows the receipt number; the Register tab updates with the drawer movement. The back button returns to step 1 without losing the cart.

> **Note:** New sales can only contain products stocked in Inventory — free-typed manual lines are no longer accepted. Older manual sales remain visible in History and reports.

## Managing Customers

1. Open the **Customers** tab (visible to anyone with POS access).
2. The list shows every directory customer with any outstanding balance; tap one to edit name, phone and notes, or remove them. The **Customer** button adds a new entry.
3. This is the same directory the sale checkout picks from — fill customers in once here instead of re-typing them at the till. **Walk-in Customer** is the built-in default for sales with no named buyer.

## Collecting Credit / Loan Repayments

1. Open the **Credit** tab (visible to anyone with POS access).
2. Each customer with an outstanding balance shows their amount owed — the loan portion of their completed sales minus what they have already repaid. Customers who have paid everything off drop off the list automatically; their repayment records are kept, not deleted.
3. Tap a customer to see their balance and repayment history.
4. Enter the **Cash** and/or **Bank** amount collected, add an optional note, and tap **Collect**. Cash repayments land in the open shift's drawer; the balance updates immediately.
5. Customers are added and removed on the **Customers** tab, not here. If a sale is voided or a credit is refunded, the balance disappears on its own — nothing to clean up manually.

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
