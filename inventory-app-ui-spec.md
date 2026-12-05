# Reference App Spec: Inventory + Purchased Screens (for Flutter agent)

Source: 5 phone screen recordings (288x624 px, iPhone, portrait) of a mobile business app (Ethiopian shop/wholesale system, currency "Birr", Amharic + English data). Everything below is what is visible in the recordings. Items marked **(inferred)** are my reading, not directly shown. Items marked **(not shown)** never appeared in the videos, so ask the owner before inventing them.

Goal: make our system look and behave like this one, especially the Inventory module.

---

## 0. Global design language

**Overall feel:** clean, soft, rounded, light theme. Pale blue-grey cards on a near-white background, a dark navy floating bottom bar, green for money and primary "add/finish" actions, blue for links and active tabs.

**Colors (approximate, sampled by eye, confirm with a color picker if exact match is needed):**
- Screen background: near white (#FBFBFD)
- Top app bar on list screens: very light lavender-grey (#F1F0F5), no shadow
- Top app bar on form screens (Inventory Item, Units): pale mint green (#E8F3EC)
- Card background (list rows): light blue-grey (#E3ECF7)
- Letter tile inside a card: slightly darker blue-grey (#CBD8E8)
- Bottom bar: deep navy (#12375F)
- Primary green (FAB, Finish button, prices, "Add Quantity" outline): about #3DB46D
- Link / SKU blue: about #2B6CB8
- Active segmented tab: strong blue (#1F6FD0) with white text
- Danger red: status dot, trash icons, Inactive text, about #E04B4B
- Text: dark navy (#1B2B4B) for titles and values, grey-blue for labels
- Input field fill: very light grey-lavender (#F2F3F8), no visible border until focused
- Snackbar: dark charcoal (#2A2A30) with white text, full width, pinned at the bottom

**Shapes:**
- Cards: radius about 12-14, no heavy shadow
- Inputs: radius about 10-12; the search bar and dropdown boxes are fully pill shaped
- Buttons: Next (navy) and Finish (green) are fully rounded pills, full width or half width; Previous is a white pill with a navy outline
- Letter tile: rounded square about 44x44 with a bold centered letter

**Fonts (best visual match):**
- Latin text looks like **Outfit** (geometric, rounded sans). Titles are semi-bold, values medium, labels regular and small. Use Google Fonts `Outfit` as the base for the whole app.
- Table headers and some detail labels look slightly like Poppins; if only one font is used, use Outfit everywhere.
- Amharic (Ethiopic) text renders with the system Ethiopic font (Noto Sans Ethiopic style). Do not force a Latin font on it; make sure the font fallback includes Noto Sans Ethiopic.
- Approximate sizes: app bar title 16-17 semibold; card item name 11-12 bold; card secondary text 10; SKU 10 medium blue; price 12-13 semibold green; field label 10-11 grey; field value 12; section heading ("Item Detail", "Description") 13 semibold; bottom nav labels 8-9.

**Number / currency formats (they are inconsistent in the original, copy as-is):**
- Inventory list price: `Birr. 5800` (with a period after Birr, no thousands separator, no decimals)
- Item detail prices: `Birr 700.0` (no period, one decimal)
- Purchase list and preview totals: `Birr 4,868,000.00` and `Birr. 6,438.41` (thousands separators, two decimals; the preview table uses "Birr." with a period)
- Quantities: number followed by the unit name, e.g. `29 ካርቶን`, `158.75 ኩንታል`, `32.5 ካርቶን`. Decimals allowed (32.5, 95.25).
- Dates: `2026-11-30` (ISO) in inventory tables and the Purchase Preview; `30/11/2026` (DD/MM/YYYY) on the purchase list cards.

**System feedback patterns:**
- Loading: a small circular spinner (thin ring, purple-navy). Full-screen centered when opening a page; small round white chip with spinner at the top when pulling to refresh; spinner at the bottom of the list while loading the next page.
- After a successful save: dark snackbar at the bottom, text `Inventory updated!`, then the previous screen is shown and refreshed.
- Empty list: centered grey text `No Inventory Found` (FAB and bottom bar remain).

---

## 1. App shell and navigation

- **Top bar (list screens):** left hamburger icon (opens a side drawer, **(not shown)**), centered title, right vertical three-dot overflow icon. On detail/child screens the hamburger is replaced by a back arrow.
- **Bottom navigation:** a floating navy pill (rounded, inset from screen edges, sits above the bottom safe area) with 5 items: **Home, Sales, Purchased, Inventory, Account**. The selected item is lifted into a white circle with the navy icon inside and its label below; unselected items are white icons with tiny white labels.
- **FAB:** green circle with a white "+" at bottom right, floating above the bottom bar. On Inventory it starts "add item"; on Purchased it starts "new purchase".
- Home, Sales and Account screens are **(not shown)**.

---

## 2. Inventory list screen

Title: `Inventory`. Search is hidden by default (it lives in the overflow menu).

**Each row (card), left to right:**
1. Letter tile: first character of the item name, uppercase (e.g. `S` for "Shama tlku"; numeric names show the digit, e.g. `3` for "3 Litter wonderful").
2. A small **status dot** at the bottom-right corner of the tile, overlapping its edge:
   - green = healthy stock
   - red = out of stock (qty 0) **or low stock (inferred)**. "3 Litter suf" has 13 cartons and a red dot while "Shama tlku" with 29 has green, so the red threshold is probably the item's reorder quantity.
3. Text block: item name (bold), quantity + unit below it (e.g. `29 ካርቶን`), SKU in blue (`SKU-00186`).
4. Price on the right, vertically centered, green, semibold: the selling price (`Birr. 5800`).

**Sorting:** newest SKU first (SKU-00187 at top, descending). Examples visible: 3 Litter wonderful (SKU-00187, 1 carton, 7440), Shama tlku (00186, 29 carton, 5800), xexer mastika (00185, 8 carton, 3000), Bella kbat (00184, 38, 8160), Shiba sendel (00183, 0, 26400, red), Solar Samuna (00182, 5, 8800), Regal (00181, 135 piece, 700), Warka samuna (00180, 32.5 carton, 7800), Jolly (00179, 0, 9000, red), Leslasa (00178, 481 piece, 730), Apple mirinda (00177, 0, red, 950).

**Interactions:**
- Scroll is infinite: when you hit the bottom a spinner appears and the next batch loads (the list was seen going down to SKU-00043 and below).
- Pull-down at the top triggers refresh (spinner chip appears under the app bar).
- Tap a card: full-screen spinner, then the Item Detail screen (section 4). Transition is a normal horizontal push; the old list slides left.
- Tap FAB: opens the Add Item wizard (section 5).

### 2.1 Overflow (three-dot) menu on the list
A small white rounded popup anchored under the three dots, with a soft shadow. Each row has a colored icon in a tinted rounded square plus a label:
1. **Print** (blue printer icon)
2. **Search** (blue magnifier)
3. **Inactive** (red circle-slash icon). This is a toggle: after tapping it the list shows only inactive items, and the same slot is relabeled **Active** (green check circle) to go back.
4. **Bulk Upload** (purple file icon)
5. **Categories** (teal shapes icon)

Behavior of Print, Search, Bulk Upload is **(not shown)**.

### 2.2 Categories dialog
Tapping Categories shows a small spinner dialog titled `Select Category` with a `Cancel` text button, then a white rounded dialog on a dimmed background:
- Title `Select Category` (bold)
- Vertical list of options, each a full-width rounded row: `All` first, then `Other`, then user categories (Amharic names such as ለስላሳ, ሳሙና, ሸቀጥ, ቅባት, ኩንታል, ዘይት). Every category except `All` has a small red trash icon on the right.
- The selected row has a pale green fill, green border and a green check circle (`All` is selected by default; in one frame ኩንታል was selected, showing a green check plus the trash icon).
- `Cancel` text button bottom right.
- Selecting a category filters the list (spinner while filtering). The trash icon deletes the category **(confirmation not shown)**.

### 2.3 Inactive view
- Shows the same card style, only for inactive items (seen: Shiba sendel, Jolly, Indomi tnshu, all with red dots and 0 stock).
- If none, shows `No Inventory Found`.
- Setting an item to Active in Edit removes it from this view; setting Inactive removes it from the normal list (Jolly vanished from the main list after being deactivated).

---

## 3. Purchased list screen (also needed to understand how stock grows)

Title `Purchased`, with a small mint-green **date filter chip** (calendar icon + dropdown arrow) next to the title, and the overflow icon.

- Full-width pill search bar under the app bar: magnifier icon + placeholder `Search purchases...`.
- **Purchase card** (light blue-grey, rounded):
  - Header band (slightly deeper blue): left = supplier name bold (`Walk In Customer`) and phone beneath (`+251900000000`); right = PO number in blue (`PO-00111`).
  - Date row: start date, a dotted arrow line with a blue dot at the left and an arrowhead at the right, end date (`30/11/2026 ●----------► 30/11/2026`).
  - Item summary: first two item names stacked on the left; in the middle, quantities with units; on the right, unit prices in Birr, separated by thin vertical lines. Example: `5 Litter liba / Sukar | 100 ካርቶን / 190 ኩንታል | 6500 Birr / 17650 Birr`.
  - Collapsible `more` link (green circle with a chevron down). Tapping it expands the card to show every item line (third item "Sosi 400 ካርቶን 1100 Birr" appeared) and the link changes to `less` with a chevron up.
  - Footer: big green total right aligned, e.g. `Birr 4,868,000.00`.
- Sorted newest first (PO-00111, 00110, 00109 ...). Infinite scroll with a bottom spinner.
- Tap a card: **Purchase Preview**.

### 3.1 Purchase Preview
App bar is lavender with a back chevron and title `Purchase Preview`, overflow icon on the right.

**Card "Purchase Order Details"** (white card, thin border), two-column label/value grid with thin divider lines between rows:
- Order `PO-00100` | Supplier `Walk In Customer`
- Order Date `2026-11-20` | Shipment Date `2026-11-20`
- Purchase Total `Birr 1,680,024.80` | Paid From Bank `Birr 0.00`
- Loan Amount `Birr 1,680,024.80` | Paid From Partner `Birr 0.00`

**Segmented tabs:** `List Item` | `Payments` | `Received` (blue pill for the active one, light track behind). Only List Item was shown.

**List Item table:** columns No. | Item | Quantity | Unit Price | Total (horizontally scrollable; the Total column is cut off on the right). Rows: `1 Hawi Tlku 120.0 ካርቶን Birr. 6,438.41`, `2 Hawi Tnshu 60.0 ካርቶን Birr. 7,790.26`, `3 Sosi 400.0 ካርቶን Birr. 1,100`.
Under the table, a rounded light-blue box: `Sub Total  Birr. 1,680,024.80`, a divider, then a larger `Total` with the amount in green.

Payments and Received tabs, and the New Purchase form, are **(not shown)**.

---

## 4. Inventory Item Detail screen

Reached by tapping a row. App bar: back arrow, title `Inventory`, overflow icon.

**Segmented tab control** (full width, pill): `General` | `Profit And Loss` | `Sold Items`. Active tab: solid blue pill with white bold text. Inactive tabs: dark text on a pale track. Tapping switches content without leaving the screen. `Profit And Loss` was **never opened** in the recordings.

### 4.1 Overflow menu on detail
Popup with: **Filter By Date** (green calendar icon), **Edit** (blue pencil), **Delete** (red trash), **Print** (grey printer). Edit opens the wizard prefilled (section 6). Filter By Date, Delete and Print are **(not shown beyond the menu)**.

### 4.2 General tab
Stack of white cards with a thin light border and large radius:

**Card "Item Detail"** (heading semibold):
- An empty pill-shaped box directly under the heading (probably the image / carousel placeholder, empty for these items).
- Two-column grid with hairline dividers between rows:
  - Item No `SKU-00178` | Item Name `Leslasa`
  - Base Units `<unit name in Amharic>` | Weight `-`
  - Buying Price `Birr 700.0` | Selling Price `Birr 730.0`
- Labels are small grey; values are navy medium.

**Section "Description":** a light-blue rounded box showing `—` when empty.

**Card "Quantity in Warehouse":** a light-blue rounded box listing one row per warehouse: warehouse name (Amharic, e.g. `መጋዘን`) left, quantity right (`481`), a divider, then `Total` and the sum (`481`). Below it, a two-column row `Future Quantity` | `Quantity on hand` (values were cut off below the fold).

The page scrolls vertically; the tab control scrolls away with the content.

### 4.3 Sold Items tab (this is the item's stock history / ledger)
White card titled `Sold Items`, subtitle `Transaction Type`, with a pill dropdown showing `All` (options not opened; presumably sales / purchase / etc.).

Below it, one **wide table that scrolls horizontally** (and the page scrolls vertically). Columns in order:
`No.` | `Partner` | `Type` | `Date` | `Before` | `Qty` | `After` | `Price` | `Total`

Row content:
- No.: running number 1, 2, 3 ...
- Partner: customer/supplier name on line one (bold-ish) with an Amharic role/nickname in parentheses, document number on line two in light grey (`SO-01353` for sales orders, `PO-00102` for purchase orders). Example: `Baru (ገጣሚ)` / `SO-01353`, `Walk In Customer` / `PO-00102`.
- Type: `sales` or `purchase` (lowercase text).
- Date: `2026-11-30`.
- Before: stock before the transaction (e.g. `511`).
- Qty: transaction quantity (`30`).
- After: stock after, with the unit appended (`481 <unit>`).
- Price and Total: show a grey `—` dash for these items (no value recorded).

Each row is separated by a thin light-blue line. The data shows the stock math working like a ledger, newest on top:
- sale: Before 511, Qty 30, After 481 (511 - 30)
- sale: 515, 4, 511
- purchase: Before 247, Qty 1000, After 1247 (247 + 1000), Type `purchase`, Partner `Walk In Customer`, 2026-11-23
- Rows run to 39+ entries, dates stepping back from 2026-11-30 to 2026-11-17.

There is no fixed header while scrolling vertically (the header scrolls away) and horizontal scroll is free-form, so the Type/Date columns sit off-screen until you swipe right.

**Profit And Loss tab:** **(not shown)**.

---

## 5. Add Item wizard (opened by the green + on the Inventory list)

Two steps: `Inventory Item` then `Units`. App bar on both is mint green with a **circular light-blue back button** (chevron) on the left and a centered semibold title. No stepper dots. Back button on step 2 or the `Previous` button returns to step 1.

### 5.1 Step 1: `Inventory Item`
Top to bottom:
- Label `Images(Up to 5 images)` and a full-width white button with navy outline and an image icon: `Upload Image`.
- Row of two fields: `Product Name *` (text) | `Unit Type *` (text). Placeholders: `Enter product name`, `Enter unit type`.
- Row of two fields: `Bought Price *` | `Selling Price *`. Placeholders: `Enter bought price`, `Enter selling price`.
- Red asterisk marks required fields. Fields are filled light grey-lavender, small, with placeholder text in lighter grey. Focused field gets a thin visible outline and a blinking cursor.
- Bottom: full-width navy pill button `Next`, pinned near the bottom of the screen above the keyboard.

**Keyboards used:**
- Product Name and Unit Type: normal text keyboard (iOS QWERTY, blue ✓ "done" key).
- Bought Price and Selling Price: **numeric pad** (digits 0-9 and delete) with an iOS-style `Done` bar above the keyboard.
- The Amharic keyboard was used for typing Ethiopic names/units, so the text fields must accept Ethiopic input.

Typed demo: Product Name `exa`, Unit Type `kk`, Bought Price `800`, Selling Price `100`. No price validation message was shown even though the selling price was lower than the bought price.

### 5.2 Step 2: `Units`
- Label `Additional Information` with a pill-shaped expandable dropdown (`Add Additional Information` + chevron). Tapping expands a bordered panel (chevron flips up) containing:
  - `Product No *` : read-only light field auto-filled with the next SKU (`SKU-00188`) and a circular **refresh** icon at the right to regenerate it.
  - Two fields side by side: `Reorder Quantity` (numeric, placeholder `Enter reorder qua...`) | `Category` (text with autocomplete).
  - **Category autocomplete:** typing `ሸ` shows a small white popup under the field with the matching category `ሸቀጥ`; tapping it fills the field (the field shows a lilac outline when focused/selected).
- Label `Added Quantities` with column headings `Warehouse` and `Onhand`.
- A full-width light-green outlined button `Add Quantity of Warehouse` (green text). Each tap adds a row:
  - Left: a `Select Warehouse` dropdown (grey pill). Options appear in a small white popup card, each with an Amharic name and the code beneath: `መጋዘን / WH-00001`, `ሱቅ / WH-00002` (warehouse and shop).
  - Middle: an `Onhand` numeric input (default `0.0`; decimal pad keyboard). Example typed value: `20`, displayed afterward as `20.0`.
  - Right: a small round pink/red trash button removes that row.
  - Multiple warehouse rows can be added.
- Bottom buttons side by side: `Previous` (white, navy outline) and `Finish` (solid green).
- While saving, the Finish button turns **grey with a small spinner**; then the user returns to the Inventory list with the snackbar `Inventory updated!`.
- Keyboard handling: the whole form scrolls up when the keyboard opens; the keyboard types are numeric with decimal point for Onhand and Reorder Quantity, and text/Amharic for Category. The Done bar sits above numeric keyboards.

---

## 6. Edit Item flow (Detail > overflow > Edit)

Same wizard, but **prefilled**:
- Step 1 shows the saved values, e.g. `Jolly`, unit `ካርቶን`, Bought Price `8500`, Selling Price `9000.0`.
- Extra field only in edit: **`Status`** dropdown below the prices. A pill with an icon: green check + `Active` or red cross + `Inactive`. Tapping opens a small white popup with both options. Selected option text is colored (green/red).
- `Next` goes to the Units step (same layout as in add; the Additional Information area was collapsed).
- `Finish` shows the grey spinner, then goes back to the detail page and shows the snackbar `Inventory updated!`; the Inventory list is refreshed in the background.

**Observed workflow:** the user set `Jolly` to Inactive, so it disappeared from the main list; then opened the Inactive list, edited `Shiba sendel`, `Indomi tnshu` and `Jolly` back to Active one by one (each time: tap row > overflow > Edit > Status > Active > Next > Finish > snackbar). After the last one the Inactive list showed `No Inventory Found` and the user switched back to the normal list.

---

## 7. Data model implied by the screens

**Inventory item:** id, sku (auto sequence `SKU-00188`), name, unit (Amharic text, free), buy price, sell price, weight (optional), description (optional), images (up to 5), category (nullable; `Other` default), reorder quantity, status (active/inactive), per-warehouse quantities.

**Warehouse:** id, name, code (`WH-00001`).

**Category:** id, name (deletable).

**Stock movement (powers Sold Items table):** item id, date, partner (name + nickname), document no (SO-xxxxx / PO-xxxxx), type (sales/purchase), before, qty, after, price, total.

**Purchase order:** PO number, supplier name + phone, order date, shipment date, line items (name, qty, unit, unit price), totals, paid from bank, paid from partner, loan amount.

Derived values: list quantity = total across warehouses; status dot = red when quantity is 0 or at/below reorder quantity (inferred).

---

## 8. Things the videos did NOT show (ask the owner before building)

- Home, Sales, Account tabs and the side drawer
- Profit And Loss tab content
- Search UI, Print output, Bulk Upload flow (template, columns, validation)
- Delete item confirmation, Delete category confirmation
- Filter By Date picker and the Transaction Type dropdown options
- Upload Image picker and how images appear (the image box looked empty)
- New Purchase form, Payments and Received tabs
- Any validation errors (required field red messages), offline behavior, error states

---

## 9. Build notes for the agent (Flutter)

- Use `Outfit` via the `google_fonts` package; add `Noto Sans Ethiopic` as fallback so Amharic renders correctly everywhere (tables, cards, keyboards).
- Build reusable widgets: `ItemCard` (tile + dot + texts + price), `FloatingNavBar`, `SegmentedPillTabs`, `LabelValueGrid` (2 columns with hairline dividers), `RoundedFormField`, `StatusDropdown`, `SnackbarInfo`.
- Wizard: keep both steps in one form state so `Previous`/`Next` do not lose data; SKU auto-generated and refreshable.
- Lists: paginated infinite scroll + pull to refresh; show a bottom spinner while paging.
- Ledger table: horizontally scrollable `DataTable`/custom table inside a card, rows separated by a thin light-blue line, vertical scroll with the page.
- Numeric fields: `TextInputType.numberWithOptions(decimal: true)` for prices, onhand and reorder quantity; show a `Done` action on iOS.
- Match spacing by eye from the screenshots (the cards have roughly 12 px horizontal margin and 8 px vertical gap).
