# Round 3 — the redesigned screens

This page covers the screens that changed in Round 3. It assumes you already
know how to [sign in and activate a device](getting-started.md).

## Sign in and activation

The sign-in and activation screens share one layout: a green brand panel with
your shop name and a white card for the form.

- **Sign in:** enter the username and password, then tap **Sign in**. The eye
  icon shows or hides the password. A wrong password says
  "Wrong username or password." — nothing else changes.
- **First run:** when the till has no accounts, the form asks you to create the
  owner. Enter the username, password and confirmation; the password must meet
  the minimum length.
- **Activation:** on a phone or tablet you enter the license code in the card
  and tap **Activate this device**. On desktop the card asks you to place
  `license.key` beside the app.
- Results and errors appear in one ✓/✗ card at the top of the app, not as a
  disappearing toast.

## Reports

Reports has eight tabs: **Sales, Purchases, Inventory, Profit, Credit,
Expenses, Bulk orders and Pickups**.

- Every tab compares the selected period with the previous period of the same
  length. The small suffix on each KPI shows the change.
- **Sales** adds a Cash / Bank / Credit payment bar, a Top customer card and a
  Best cashier card.
- **Inventory** shows stock value only for people who can see costs; everyone
  else sees just the item count.
- **Bulk orders** shows the workers' price separately and labels it
  **Not profit** — that money is collected outside the till.
- **Expenses** lists non-deposit, non-voided cash movements.
- **Pickups** lists the orders still waiting to be collected.

Use the period button at the top to change the range for all tabs at once.

## Register history and the day report

Register history shows one card per Addis business day; there is no closing
step. A day card shows the number of sales, credits and debits and the drawer
balance at the end of that day.

- On a phone, tap a day to open its detail screen. On a wide screen, select a
  day in the left list and read the detail on the right.
- The detail screen shows four KPIs (drawer start, cash in, cash out, drawer
  end) and three tabs: **Sales**, **Credits**, **Debits**. Each tab shows only
  that kind of entry; a search box filters the current tab.
- Tap **Print day report** in the day's ⋮ menu to print the Sales, Drawer,
  Credits, Debits, Top items and Voids/edits sections on A4.

## Sales and edits

- An edited sale keeps its receipt number and gains an **Edited** tag in
  history. The ⋮ menu on the sale preview can show its changes.
- When an item is edited, the quantity text now includes the billed unit
  (for example "12 kuntal"), so the receipt reads the same as the original
  sale.
- A MIXED sale spells out each tender (cash, bank, credit) in the Payments tab
  instead of claiming the whole sale was cash.

## Collect later, pickups and warehouse

- For a waiting sale you can now cancel or swap the **whole** remaining
  quantity, including the part already sent to the warehouse. The warehouse
  picklist line is reduced in the same action; a line that reaches zero is
  removed from the picking board.
- The navigation shows a **To take** badge with the number of bulk-order lines
  waiting for workers.
- Pickups and bulk orders use the same shared history cards and preview
  screens as sales and cash movements.

## Inventory, stores and stock operations

- Inventory is sorted alphabetically and shows a summary line under the
  filter pills: the item count and, for cost viewers, the total stock value.
- The Adjust and Transfer forms use the shared card and field style; the
  action button is **Post**.
- In **Stores**, the owner's ⋮ menu has **Rename**. Renaming a store keeps its
  stock and history; the new name cannot duplicate another live store.

## Printing

All printed documents now share the same black-and-white layout: shop header,
parties box, right-aligned tables, a dashed reminder box where needed,
signature lines and a footer with "Printed date · time" and "Page x of y".

- Sale receipts list TOTAL first, then cash / bank / credit, any collect-later
  reminder and the credit balance after the sale.
- Bulk orders show a **Taken** checkbox column, no discount, and the workers'
  price on its own line before GRAND TOTAL.
- Pickup slips use A5; purchase documents use a `DP-` reference.
