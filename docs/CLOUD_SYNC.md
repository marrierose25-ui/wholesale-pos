# Sync

How several devices keep one shop. The messages themselves are in
[api/synchronization-api.md](api/synchronization-api.md); this file holds the
rules.

```text
Windows / Android                     server                          browser
SQLite + sync_outbox  ── push ──►  sync function  ─► PostgreSQL ◄─ pos-api
                      ◄─ pull ──
```

A device sells without internet. A browser has no copy of its own and works only
online.

**A browser whose internet blinks.** A request that is dropped is sent once more
by itself after a second. What a press makes (a sale, a payment, a faktur, an
item) carries an id that stays the same until an answer comes, so pressing again
after "No answer from the server" counts once. While a page could not be read,
the line "No internet. Numbers may be old or missing." stands over it.

## The device's side

- **Outbox.** Every change writes one `sync_outbox` row in the same transaction.
  A sale without its row, or a row without its sale, can not exist.
- **Rounds.** The app sends what waits, then asks for news, every 3 seconds
  while something happens and up to every 60 seconds when nothing does. A sale
  or the ↻ button starts a round at once. One round is one request, plus one
  when there is something to send. A quiet device makes about 43,000 requests a
  month, and one sale costs each device about 12.
- **What the server answers** for each row: `applied` (done), `rejected` (goes
  to the refused list in Settings > Cloud Sync, with the reason, to try again or
  throw away), anything else (stays and is sent again; a row that must wait is
  tried after 2, 4, 8 … at most 60 minutes).
- **Workers' pay of a faktur** is worked out by the server. A device's own row
  that the server did not write is stored as zero, so the next pull sets that
  device right (two devices finished the same faktur, or the app is older).
- **Throwing away** (owner only, `sync/discard_refused.dart`). The device ends
  up like one that never made the change, or the entry stays. A new sale is
  removed whole. An edit, hand-over, stock operation and the like were already
  taken back when refused. A record (item, customer, store, worker) only if the
  cloud has an older copy, remembered in `settings` as `sent:<type>:<id>`.
  Everything else can not be thrown away.
- **Pull.** Each table keeps its own place (`sync_cursor.<table>`), saved only
  after its page is written. Tables come parents first. A row whose parent has
  not arrived stops its page and is asked for again; after 20 tries it is passed
  over and logged, so one broken row can not stop a shop.
- Rows younger than 15 seconds come once more on the next round, because a slow
  writer can still add an older one.
- `sync` and the web backup of `pos-api` read with the same code:
  `functions/_shared/pull_pages.ts`. Change it and deploy both.
- **Clock.** The device compares its clock with every answer. More than an hour
  off shows a red line on every page; selling goes on. A change whose
  `updated_at` is more than ten minutes ahead counts from when it was really
  made (`sentAt` says how far the clock is off; an older app sends none, and its
  change counts from the time it arrived), or nobody else could change that row
  until the real time catches up.
- Suppliers, purchase orders, the audit log and receipt counters stay on their
  own device.

## The server's side

- **Who.** A signed license proves the *device* and gives the shop
  (`customer_id`); nothing in a message can name another shop. The *person*
  comes from an actor grant: after a password sign-in the device gets a token
  for that user on that device, and only its hash is stored. The server uses
  that user for every "made by" and checks their rights. A row without a valid
  grant waits. When the server refuses a grant, the device drops it and asks for
  the password again. A worker who was switched off can not sign in: an owner
  who signs in on that device sends their work, under the owner's name.
- **Rights lost while offline.** A new sale or cash movement happened, so it is
  kept, with a `SALE_WITHOUT_RIGHT` or `CASH_WITHOUT_RIGHT` audit row. Any other
  action the person may no longer do is refused and undone on the device.
- **Staging.** A pushed row is kept in `sync_mirror` and `pos_sync_apply` books
  it, all or nothing. Sending it again changes nothing: sales, payments and
  stock movements have fixed ids.
- **Times.** A sale keeps the time it was made, also when it arrives days later:
  at most 90 days back and 10 minutes ahead. Other dates become the time it
  arrived, and the device takes the corrected time back.
- **Every change of a row gives it a new `received_at`**, so other devices hear
  of it.
- An owner account can not be made or changed through sync, only online.
- **A new password goes to the cloud first** (`password_session`) and is kept on
  the device only when the cloud took it. So it needs internet. When the answer
  got lost, asking again with the same new password settles it. A new password
  that arrives from the cloud ends the old one on every device.

## One truth on every device

- **The server's row wins** on a device that has nothing unsent for it. Dates
  are not compared: a device with a fast clock would keep its own row for good.
- **Every answer brings the server's row back**, also after a refusal
  (`send_again`). An entry that arrives a second time, because its answer got
  lost, brings them once more, whether it was applied or refused.
- **A refused action is undone on its device** (`SyncPullApplier.undoRefused`):
  a sale or purchase edit, goods given or cancelled, a warehouse line, a
  faktur's goods or payment, Salesman goods taken back or a payment undone. The
  entry stays in the refused list.
- **Two people change the same sale or purchase offline:** the first to arrive
  stays. **The same faktur:** both changes are kept, but goods are given once.
  The second device that gives them is refused, and an edit or a cancel that
  comes after goods were given can not go below them. A Warehouse list of a
  ቀሪ እቃ sale never says more was given than the sale does. **The same Warehouse
  line:** both gives are added up, never above what the line asks for. The same
  new item made on two devices stays as two, the second as "Name (2)". The same payment
  undone on two devices counts once, with the name and time the server kept.
- **Void.** Someone with the right may void offline. The device sends it with
  their grant (`owner_void_session`), without asking the password again. If the shop
  decided otherwise meanwhile, the void is undone here and stands in the refused
  list. One device approves and another turns down: it ends as voided, because
  goods and money went back.
- **A sale made offline is accepted** although its item was hidden, its store
  closed or its customer deleted meanwhile; the customer comes back. Only
  changing a deleted customer's name or number does not bring them back.
- **A deleted worker keeps a row on the server**, so a phone that was offline
  hears of it and refuses the sign-in.
- **Two offline drawers** become the shop's one open drawer; their sales,
  payments and cash move with them.

## Stock

Warehouse picklist quantities carry their scale with the row. Requested and
given amounts are compared in the same scale. Older messages without a scale
keep the server's stored scale.

A give and an owner's undo of it travel with the line as
`give: {id, qty, undone}`, and the server adds `qty` to what it has. The ids it
counted stay in `picklist_items.give_ids`, so one sent twice counts once. Later
goods get an `UNDO_PICKUP` row too. A row without `give` (an older app) sends
only the new `taken_qty`: on a plain list that is the new total, also
when it is lower. On a ቀሪ እቃ list such a row comes from goods taken off the
sale: what was given stays, and the server takes the goods off its own list.

- Selling takes stock off in the sale's own transaction, only from a store with
  `pos_direct_deduction`. Each line has one movement `stock:<line id>:deduct`
  and at most one `stock:<line id>:restore`. Transfers, counts, purchases and
  fakturs are one `stock_operation` with its movements.
- **A store deleted while it was in use.** Goods that somebody moved, counted
  or bought into it without internet are real, so the store comes back with
  them (with a few letters behind its name if the name is taken).
- **Sold twice offline.** The sale stays, its deduction is refused and an
  `inventory_sync_conflicts` row tells the owner to count the item. Stock never
  goes below zero. A faktur takes what there is, and gets the rest when goods
  come in (`settle_short_fakturs`).
- The pull sends only movements that were applied, in the order the server gave
  them (`cloud_seq`), so no device counts one twice.
- Changing how many small units are in a big one keeps the count in the biggest
  unit: every store's stock is changed by a posted adjustment.
- **Average cost** is the server's. A device never sends it.
- A void or a return brings goods back at the cost they left with.

A sale a till made before it heard of a carton size change is kept at the size
it was sold with, and a purchase or its edit at the size it was bought with.
Goods refunded from ቀሪ እቃ come back in the size of today. The web, which is always online, refuses a size the item no
longer has.

## Faktur

`bulk_order_cancels` records the lines of each refund group. A cancel row
counts only when the corresponding quantity was cancelled on the faktur.

- Making a faktur takes its goods out of the stock (`bulk_order_reserve`); an
  edit or a cancel sends only the difference. Giving goods moves no stock.
- `LATER` marks goods left for pickup.
- The front balance (የፊት ቀሪ) is part of the total, never of revenue, cost or
  profit.
- Cash is booked on the shop's open drawer on the server.

## Other rules

- **Berari** (`walk-in`) keeps its name, has no phone and no credit.
  **Home/Giveaway** (`giveaway`) needs a reason; what is paid on top is its
  total, never a loan, and it can not be edited. The server holds both to it, whatever a device sends.
- **Customer numbers** are given by the server and never used again.
- **Refunds** keep their way (cash, bank with its name, or both) and the day the
  device gave them. The server works out the amount itself. A void of a loan sale
  that was partly paid back is refused until the owner says how it goes back;
  the server then charges the account (`refund:<sale id>`, or
  `refund:<revision id>` for returned goods that were on loan).
- **A sale's warehouse list follows the sale.** The sale decides the amount
  (`pos_fit_sale_lines`, after every edit and every list message), the warehouse
  what was given; neither overwrites the other. An item that left the sale keeps
  only what was given. Goods come off the list only by a void or a return.
- **Warehouse lists of a ቀሪ እቃ sale never ask for more than still waits.** When
  two devices sent, gave or refunded the same goods, the server takes the rest
  off the lists (`pos_take_off_warehouse`). A list without goods left is gone.
- **Refunded goods go back to the store they came from**, also goods that an edit
  added to the sale. A void after it returns only what was still out.
- **A Salesman payment counts once the owner says so.** The server writes a
  worker's payment as `PENDING`, whatever the device sent, and only an owner's
  answer changes it. The first answer stays. Its cash is on the drawer that was
  open when the owner answered.
- **Salesman bought prices** are sent only to a device with an owner's live
  grant.
- **Practice sales** of the `demo` account stay out of the reports and the
  drawer, and are never sent.

## Keeping the server small

`pos_tidy`, run by `sync` after about one push in 50, deletes staged copies that
were applied more than 60 days ago, warehouse lists finished more than 90 days
ago (devices keep theirs) and old rate-limit counters. Sales, money and stock
are never deleted. What stays is about 5 KB a sale: 30 sales a day are about
165 MB in three years, 60 a day about 330 MB, plus fakturs and purchases. Photos
are not in these numbers. The free plan holds 500 MB.

## Two ways to connect

- **The `sync` function** is what every shop uses. Its address comes from
  `WHOLESALE_POS_SYNC_FN_URL`, or from the licensing address with `/sync`
  instead of `/licensing`. The app holds no server key.
- `SupabaseSyncBackend` writes to the tables directly with the project's secret
  key. It is only for the owner's own PC, and a phone refuses it unless
  `WHOLESALE_POS_UNSAFE_EMBED_SYNC_SECRET` is set. Never give such a build away:
  the key can be read out of it.

Without either, the app works on its own and the changes wait in the outbox.

## Tests

- `frontend/test/core/sync/` with a real database and a stand-in server.
- `backend/supabase/tests/two_devices/run.sh`: the real `sync` function on this
  machine. Two devices work a week and lose half of their requests; with
  `SEED=<number>` a random mix of browsers, phones and computers presses every
  action. Every table and every number on screen must then be equal everywhere.
- `frontend/test/integration/sync_matrix_live_test.dart` writes to a live server.
  Never run it without a staging project made for it.
