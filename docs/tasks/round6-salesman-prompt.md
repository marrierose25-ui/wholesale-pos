# Round 6, part 2: Salesman, prompt for the implementation agent

Written 2026-12-23 by the architect. Aymeni approved the mockup on 23 December. Run this only AFTER the main Round 6 prompt is finished, checked and committed by the owner. The mockups are in `docs/tasks/round6-mockups/salesman/` (stepNN-wide.png, stepNN-phone.png). Copy this file to `docs\tasks\ROUND6-SALESMAN-PROMPT.md`. Paste everything between the two lines as one message in a new chat.

---

```text
SALESMAN. You add one new feature to the wholesale POS. The architect made every design decision and the client approved the screens. Implement exactly what is written. Do not redesign, do not ask questions the spec answers. If two sentences contradict each other on money, stock or permissions, stop and ask the owner. Progress file: docs/tasks/ROUND6-SALESMAN-PROGRESS.md, one line per item ID.

"Salesman" is only the name of the feature. It is not a person and not a user.

== 0. SAFETY RULES ==
Sections 0, 1 and 3 of docs/tasks/ROUND6-PROMPT.md are binding here too. Read those three sections first. Changes:
- git: HEAD must be the owner's commit of Round 6 (schemaVersion 53, migration 20270123 present) and the tree clean except docs/tasks/ files and the five known demo files named in section 2 of ROUND6-PROMPT.md. If not, stop and tell the owner.
- schemaVersion becomes 54: `if (oldVersion < 54) await _applySalesman(db);` after the v53 block, and the same call in _onCreate after _applyRound6. Fixture snapshot fresh_v54, demo seed refresh, version numbers in the docs, as in Round 6.
- ONE server file backend/supabase/migrations/20270124000000_salesman.sql, one test file backend/supabase/tests/salesman_test.sql, registered in ci.yml and run_sql_suites.sh. Do not edit 20270123 or older.
- Phases J, K, L, M. After each one: analyze clean, its tests pass, a short report (max 30 lines, exact test counts), then STOP and wait for "next phase".

== 1. THE MODEL ==
N1. Salesman stands alone. It never touches products, stores, store_inventory, stock_movements, sales, shifts, cash_movements, pos_customers, or any existing report, Dashboard, Register, Sales history or drawer. Not one existing total may change.
N2. ITEM = one load (batch): name, unit, bought price, selling price, quantity that came, date. The bought price already holds every cost. Another load of the same product is a new item. Typing a name that exists (trimmed, any letter case) saves the next number: Sosi, then "Sosi 2", then "Sosi 3" (base_name + batch_no, batch_no = highest of that base + 1). Batches never mix.
N3. LEFT = quantity that came + Σ adjustments − Σ quantity of sales that are not cancelled. Always computed, never stored.
N4. SALE = one item, one customer, one quantity, one unit price. Number S-00001 (label from sale_no, like the F- numbers: MAX + 1 in the same transaction; the server gives its own on arrival, copy pos_assign_bulk_order_no). Total = round half up(quantity × price). Stock goes down when the sale is saved.
N5. STEPS, each a time and a user: saved → released → given; paid is computed (Paid >= Total); in history. Cancelled.
   - Release: sends the sale to Warehouse > Orders > Salesman.
   - Give: in Warehouse, the whole quantity in one tap. No part giving, nothing goes to ቀሪ እቃ. Cannot be undone.
   - Cancel: until the goods are given, also after Release. Left goes back up by itself (N3); the sale leaves Warehouse; it no longer counts in sales, profit, not paid, cash received or bank received. Its payment rows stay stored. No question about giving money back.
   - Pay: "Mark as paid", cash and/or bank, part allowed, never more than Remaining, also before Release. Not on a cancelled sale. No shift is needed and no drawer changes.
   - Send to history: only when given AND fully paid. Then read-only.
N6. ADJUSTMENT: up or down on one item, reason required, never below 0 left. It is not a sale and not profit.
N7. PROFIT of an item = Σ over its not-cancelled sales of (Total − round half up(quantity × bought price)). It counts when the sale is saved. Changing the bought price recalculates the item's profit; changing the selling price changes only new sales.
N8. EDIT. A sale: until its goods are given and it is not cancelled: customer, quantity, unit price. Quantity cannot go above left + its own old quantity; the new Total cannot be below what is already paid. An item: name, unit (only while it has no sales), bought price, selling price, quantity that came (left cannot go below 0). Editing the name changes this item only.
N9. WHO. Feature key 'salesman': see items (without bought price and profit) and sales, add a sale, add a Salesman customer inside that sale. Everything else is the owner: new and edited items, adjustment, release, pay, cancel, edit a sale, history button, dashboard, bought price, profit. Giving in Warehouse: owner, 'warehouse', 'warehouse_fill' or 'bulk_orders_take'.
N10. The bought price is secret. It is never in a payload, table, log, error message or API answer that a cashier or the shared device sync can receive. "Below the bought price" warnings show to the owner only.
N11. Two tills offline may sell the same goods. A synced sale is never refused for stock: Left may become negative and shows red. Sales made on the web are refused when Left is too small, like on the tablet.

==================================================================
PHASE J: DATA (pure rules, tablet database, repository)
==================================================================
J1. pos_core: entities SalesmanItem, SalesmanSale, SalesmanPayment, SalesmanAdjustment, SalesmanCustomer and SalesmanMath (left, total, paid, remaining, profit, dashboard) with BigInt half-up maths like CostMath. Quantities in milliunits, money in minor units. The cost is a separate nullable argument, not a field of SalesmanItem: a cashier's object cannot carry it.
J2. Tables (v54), all with id TEXT PRIMARY KEY, created_by, created_at, updated_at unless noted:
   salesman_items: base_name, batch_no, name, unit, selling_price_minor_units >= 0, quantity_milliunits > 0, came_at.
   salesman_item_costs: item_id PRIMARY KEY, bought_price_minor_units >= 0, updated_by, updated_at.
   salesman_customers: name (unique among them, trimmed, any case: reuse the existing one), phone null.
   salesman_sales: sale_no, item_id, customer_id, quantity_milliunits > 0, unit_price_minor_units >= 0, released_at/by, given_at/by, cancelled_at/by, archived_at/by.
   salesman_payments (append-only): sale_id, method CASH or BANK, amount_minor_units > 0.
   salesman_adjustments (append-only): item_id, delta_milliunits <> 0, reason not blank.
   Export and import carry all six (the backup is the owner's; the cost stays in it).
J3. SalesmanRepository in pos_contracts; SqfliteSalesmanRepository in pos_local_engine: listItems, getItem, createItem, editItem, adjust, listSales(filter), createSale, editSale, release, give, pay, cancel, archive, listCustomers, listToGive, dashboard. Every rule of N1–N9 is checked here inside the transaction, with the user's rights read from the users table (requireFeature with aliases, the owner check of the other repositories). Reads return cost and profit only for an owner. Every write: audit row (no bought price in its text) + outbox row in the same transaction.
  Test: backend rules on a real in-memory SQLite, the client's example word for word:
   1. Sosi 400 carton, bought 900, selling 1,000. 2. Omer buys 50: total 50,000, profit 5,000, left 350. 3. Release: listToGive has it. 4a. Cancel: left 400, listToGive empty, sales 0, profit 0. 4b. (second sale of 50) release, give 50: cancel refused. 5. Pay 20,000 cash: remaining 30,000, history refused. 6. Pay 30,000 bank: history allowed. 7. New load "sosi", 400 at 920, selling 1,050: named "Sosi 2"; Sosi's numbers unchanged. 8. Adjustment −20 "megazen" on Sosi 2: left 380, sales and profit unchanged, store_inventory unchanged.
   Then Sosi 2: sell 20 at 1,050, pay 11,000 cash. Dashboard: sales 71,000; profit 7,600; stock value 350 × 900 + 360 × 920 = 646,200; not paid yet 10,000; cash received 31,000; bank received 30,000.
   Also: paid then cancelled sale leaves the dashboard; edit quantity above left refused; edit total below paid refused; bought price 900 → 950 makes Sosi's profit 2,500; every owner-only call by a cashier refused; a cashier's listItems has no cost.
   And: an existing-day test (reconcile_round6_test) with these Salesman steps added in the middle gives exactly the same numbers as without them.

==================================================================
PHASE K: SERVER AND SYNC
==================================================================
K1. Migration: the six tables with (customer_id, id) keys, RLS on and all rights revoked from anon and authenticated like the other tables; core functions for each write with the actor and the rules of N5–N9; list and dashboard functions. Profit and cost come only from functions that check for an active owner.
K2. pos-api actions with a modules/salesman/ folder: salesman_items, salesman_sales, salesman_customers, create_salesman_sale (["salesman"]); salesman_to_give, give_salesman_sale (["warehouse","warehouse_fill","bulk_orders_take"]); save_salesman_item, adjust_salesman_item, edit_salesman_sale, release_salesman_sale, pay_salesman_sale, cancel_salesman_sale, archive_salesman_sale, salesman_dashboard, salesman_costs (OWNER_ONLY). 'salesman' goes into FEATURE_KEYS and into features.dart as "Salesman"; it is not a default permission. CloudSalesmanRepository on the web side.
K3. Sync entities: salesman_item, salesman_item_cost, salesman_customer, salesman_sale (mutable), salesman_payment, salesman_adjustment (ledger). Payloads carry 'actor_id' and the batch rule of Round 6 E9 covers salesman_sale and salesman_item too. ENTITY_ALIAS, MUTABLE_ENTITIES, ordering CASE (item and customer, then cost and adjustment, then sale, then payment), _ledgerOwners for the demo account, pull applier.
   salesman_item_costs is NOT in PULL_TABLES, ever. The pull has no user, only a device licence, so anything in it reaches every cashier's tablet. An owner's device gets the costs with the owner-only action salesman_costs when the owner is signed in and opens Salesman online, and stores them in salesman_item_costs; without a cost yet, bought price and profit show "–", never 0. When someone who is not an owner signs in on a tablet, delete that table's rows whose cost was already pushed (their outbox row is synced); rows not yet pushed stay until they are.
   Apply rules, because the server sees a sale's final row before its payments and adjustments:
   - A cashier may create a sale; released, given, cancelled, archived, price or quantity changes after that need the owner, except given_at, which N9 allows to warehouse users and only on a released sale.
   - given_at, once set on the server, is never cleared, and a cancel that arrives after it is refused as a conflict the owner can see. An older version of the sale never overwrites a newer one (updated_at), except that it may add given_at.
   - Stock and "paid above total" never reject a synced row (N11).
  Test (salesman_test.sql + deno): two shops cannot see each other's rows; a cashier's create works and every owner action refuses; the pull table list has no cost and a pull answer of every Salesman table contains no key with 'bought' or 'cost'; the example of J through pos_sync_apply in one batch gives the same dashboard; a replay changes nothing; warehouse user gives but cannot cancel; give and cancel racing.

==================================================================
PHASE L: SCREENS
==================================================================
L1. Menu: Salesman between Purchased and Customers, both shells, for the owner and 'salesman'. Users screen shows the new tick.
L2. Salesman page: header "+ New item" (owner), tabs Items | History | Dashboard (Dashboard: owner only). Items: pills Selling / Finished with counts (Finished = nothing left); cards with name, "Came 23 Dec 2026", price per unit, Left big, bar, "50 of 400 sold", "1 sale". step01, step07.
   New item: name, unit, bought price, selling price, quantity. When the name exists, small text "Saved as Sosi 2".
L3. Item page: tiles Left ("of 400 that came"), Sold, Sales, Profit ("bought at 900"; owner only), Customers = its sales; buttons Adjustment (owner), "+ Add customer", ⋮ Edit item (owner). step02, step08.
   Add customer: customer (type-ahead on the Salesman list, "Add <name>" when new), item, unit and price filled in, quantity typed, total. Owner sees "Below the bought price" when it is.
   Adjustment: Add or Take off, quantity, reason; shows Left after. Its past adjustments are listed on the item page under the customers.
L4. Sale page: Customer, Date, line table (Item / Unit / Qty / Unit price / Total), "Left: 350 carton of Sosi.", right column Total / Paid / Remaining, Steps (Saved, Released, Given, Paid, In history), buttons by state: Release (blue), Mark as paid, Cancel sale, Edit; after giving only Mark as paid; when given and paid Send to history (green). A cashier sees the page without the buttons. step03, step05, step06.
   Mark as paid: Cash and Bank fields, "Remaining 50,000", part allowed.
L5. History tab: sales sent to history, and cancelled ones with a chip "Cancelled"; the shared history layout, search and period.
L6. Dashboard tab: tiles Sales, Profit, Stock value, Not paid yet ("1 to collect"), Cash received, Bank received; table Item / Came / Sold / Adjusted / Left / Bought at / Sales / Profit with a row All; card "Profit by item". step10. Phone: tiles two per row, one card per item instead of the table.
L7. Warehouse > Orders: third pill "Salesman" with its count, for the users of N9 (the page appears in the menu for them already). Cards: customer, S-number, item, quantity, chips Salesman and Released. Tap → page with the one line and one button "Give 50 carton", confirm once, done. step04, main mockup 28. The Warehouse badge counts it. It never appears under ቀሪ እቃ. Prints: the warehouse list for this order, clean style of Round 6, no price.
   A user with only 'salesman' does not see Warehouse. A user with only 'warehouse' does not see Salesman.
  Test: the example of J clicked through the screens at 1280 and 400 wide; a cashier's screens contain no "Profit", "Bought", 900 or Dashboard tab; layout tests without overflow for every page; give from Warehouse as a warehouse user.

==================================================================
PHASE M: CLOSE
==================================================================
M1. Full run as in S3 of the Round 6 prompt, exact counts. M2. Docs: DATABASE.md (v54), migrations/README.md, feature-ownership.md (tables, rights N9, the cost rule N10), CLOUD_SYNC.md (entities, why the cost is not pulled), docs/api/*, api-action-inventory.md, verification-history.md, version numbers. `graphify update .` once.
Final report (max 45 lines): items done / partial / skipped, schema and server objects, exact test counts, files deleted, what the owner must check by hand.
```

---
