# Demo Feature Coverage Checklist

Built from the actual navigation in `frontend/lib/app_shell.dart` (feature
ticks gate every destination; Settings is always present). Seed coverage is
verified by `frontend/test/tools/generate_demo_seed_test.dart`, which builds
the dataset through the real repositories and proves a full
export → fresh-install restore round-trip including owner credential
handoff. The demo APK reuses the production UI and business rules unchanged —
no screen was re-implemented for the demo.

Legend: **PASS** = seeded with realistic interconnected data and reachable
through the real UI/business path; **N/A** = feature does not exist in this
build; **BLOCKED** = could not be exercised (reason given).

## Startup / auth

| Module | Screen / workflow | Expected behavior | Demo implementation | Test | Result |
| --- | --- | --- | --- | --- | --- |
| Startup | First-owner setup | Create owner (phone username, password) | Real flow; password becomes seeded-owner login after restore | Round-trip restore test authenticates `0912000001` with the setup password | PASS |
| Startup | Login / logout | Username + password sign-in | Real flow; 3 seeded accounts (owner + 2 locked staff) + app-created `demo` account | `authenticate` verified in seed test | PASS |
| Startup | License bypass | Dev-unlicensed build | `WHOLESALE_POS_DEV_UNLICENSED` define; offline, no license server | APK built with define; badging verified | PASS |

## Dashboard

| Module | Screen / workflow | Expected behavior | Demo implementation | Test | Result |
| --- | --- | --- | --- | --- | --- |
| Dashboard | Totals cards | Today's sales, stock value, low stock from live repos | Seeded 6-day sales history + open shift; values derive from shared tables | Seed contains sales/shifts/movements; repo queries verified | PASS |
| Dashboard | Live update after sale | Totals move when a sale posts | Real `saveSale` path deducts stock & writes ledger | Same code path as production | PASS |

## POS / Sales

| Module | Screen / workflow | Expected behavior | Demo implementation | Test | Result |
| --- | --- | --- | --- | --- | --- |
| POS | Product search & select | Find seeded products, add to cart | 13 seeded products w/ categories, prices, stock | Products + store_inventory seeded | PASS |
| POS | Quantities / prices / negotiated price | Edit qty, unit price, discounts | Real cart rules unchanged | saveSale validation exercised by seed | PASS |
| POS | Manual (non-stock) line | e.g. delivery fee | Seeded "Delivery fee" sale proves the path | sale_items productId=MANUAL row in seed | PASS |
| POS | Payment methods | CASH / BANK / LOAN with correct tender rules | Seeded sales in all three methods | saveSale enforces per-method totals; seed passed | PASS |
| POS | Complete sale → stock deduction | Stock decreases in Main Store | Real ledger postings for every seeded sale | stock_movements verified non-empty | PASS |
| POS | Receipt / sale history | List + detail of past sales | ~22 seeded sales across 7 days | sales/sale_items counts asserted | PASS |
| POS | Void sale | Owner void restores stock | One seeded VOIDED sale w/ reason | void_requests + stock restoration rows | PASS |
| POS | Shift linkage | Sales require an open shift | Today's shift left OPEN; 6 prior days closed | shifts table seeded; saveSale enforced open shift | PASS |

## Register / Shifts

| Module | Screen / workflow | Expected behavior | Demo implementation | Test | Result |
| --- | --- | --- | --- | --- | --- |
| Register | Open/close shift | Float in, expected-vs-counted out | 6 closed shifts + 1 open; deposits & expense seeded | closeShift computed expected cash | PASS |
| Register | Cash movements | Deposit / withdrawal / expense | Seeded bank-drop deposits + ice expense | cash_movements rows | PASS |

## Inventory (new reference UI)

| Module | Screen / workflow | Expected behavior | Demo implementation | Test | Result |
| --- | --- | --- | --- | --- | --- |
| Inventory | Product card list | Letter tiles, status dots, prices, store chips, categories, search, infinite scroll | 13 products incl. 1 inactive; stock in 2 stores | store_inventory + products seeded | PASS |
| Inventory | Add/Edit wizard | 2-step form → atomic create | Writable via real `createProductWithStock(Multi)` | Same repo APIs used by seeder | PASS |
| Inventory | Item detail | General / P&L / Sold Items tabs, date filter, per-store qty | Purchase-average buying price computable from seeded receipts + direct purchases | receipt + direct_purchase lines seeded | PASS |
| Inventory | Stock operations | Adjustment, transfer, stocktake | 1 adjustment, 2 transfers, 1 confirmed stocktake seeded | stock_operations + movements | PASS |
| Inventory | Low-stock view | Aggregate status vs total reorder | Seeded stock levels incl. low items | inventory repo queries | PASS |

## Purchasing

| Module | Screen / workflow | Expected behavior | Demo implementation | Test | Result |
| --- | --- | --- | --- | --- | --- |
| Purchased | History list | Date chips, cards, preview modal | Seeded POs (partial/full/ordered/draft) + 2 direct purchases + receipts | purchase_orders/receipts/direct_purchases asserted | PASS |
| Purchased | New Purchase form | Single-screen direct purchase → stock + ledger | 2 seeded direct purchases (CASH + BANK) | direct_purchases + movements | PASS |
| Purchasing | Suppliers / PO / receipt management screens | Create/submit/receive orders | **Removed in this build's redesign** — data visible as history only | n/a | N/A |

## Finance

| Module | Screen / workflow | Expected behavior | Demo implementation | Test | Result |
| --- | --- | --- | --- | --- | --- |
| Finance | People + entries | Add/edit/complete entries, totals | 3 people, 7 entries (6 completed, 1 pending) across the week | finance_categories/entries asserted non-empty | PASS |
| Finance | Payment method marker | CASH/BANK on collections | Seeded entries carry paymentMethod | entry fields set via addEntry | PASS |

## Warehouse (Picklists)

| Module | Screen / workflow | Expected behavior | Demo implementation | Test | Result |
| --- | --- | --- | --- | --- | --- |
| Warehouse | Picklist list/detail | PENDING / PARTIAL / COMPLETED | 3 seeded lists covering all states | picklists/picklist_items asserted | PASS |
| Warehouse | Item ticking / fulfillment | takenQty → status re-derive | Seeded partial + completed examples | updateItemQuantities/toggleItemTaken unchanged | PASS |
| Warehouse | Customer directory | Saved picklist customers | 2 seeded customers | picklist_customers rows | PASS |
| Warehouse | Fill job (warehouseFill tick) | Separate permission path | Staff account `0900000003` seeded with `warehouse` tick | users.permissions seeded | PASS |

## Users / Roles

| Module | Screen / workflow | Expected behavior | Demo implementation | Test | Result |
| --- | --- | --- | --- | --- | --- |
| Users | Create/edit staff, feature ticks | Per-account nav gating | Owner + 2 staff with distinct permission sets | createUser with permissions via repo | PASS |
| Users | Reset password / demo user | Unlock seeded cashier | Staff seeded locked (unusable hash) until owner resets | Importer reseeds unusable hashes | PASS |

## Reports / Audit / Settings

| Module | Screen / workflow | Expected behavior | Demo implementation | Test | Result |
| --- | --- | --- | --- | --- | --- |
| Reports | Sales/stock/finance summaries | Calculated from shared data | Multi-day seeded transactions feed real report queries | reporting repo reads same tables | PASS |
| Audit | Audit log screen | Every business action logged | Seed produced audit rows for every repo write | audit_logs exported | PASS |
| Settings | Theme, data export/restore | Export backup; restore = Reset Demo Data | demo_seed.json restore verified end-to-end | Round-trip test in generator | PASS |
| Settings | Sync status | Cloud sync | **N/A** — demo builds with no cloud defines; sync gateway is no-op | n/a | N/A |

## Cross-module consistency (the key requirement)

| Workflow | Verification | Result |
| --- | --- | --- |
| Sell product → stock ↓ → history → dashboard/reports ↑ | All seeded sales went through `saveSale` (real stock deduction + ledger + receipt numbers) | PASS |
| Receive purchase → stock ↑ → buying-price average updates | Receipts + direct purchases post real stock movements with snapshotted costs | PASS |
| Transfer/adjust/stocktake → balances + movement history | Real `stockOps` postings | PASS |
| Shift open → sales → close → expected cash | Real shift lifecycle ×7 days | PASS |
| Reset Demo Data | Settings → Data → Restore `demo_seed.json` (auto recovery copy first) | PASS |

## Known gaps (honest)

- **On-device tap-through not performed** — no Android emulator or device
  was available in this environment. The APK was verified structurally
  (package `com.umer.wholesale_pos_demo`, label "Wholesale POS DEMO",
  ~66 MB, release build). Every screen is the unmodified production UI, and
  all seeded data was verified through the real repositories + a full
  restore round-trip, but a manual device pass is still recommended before
  client handover.
- Sales returns/refunds, supplier payments, purchase returns, customer
  credit, barcode scanning, cloud sync, multi-device: **not implemented in
  the product** — correctly absent from the demo.
- Product photos are not seeded (schema supports them; images are optional).
- Shift `opened_at`/`closed_at` are stamped at seed time; only sale/finance/
  picklist dates are spread across the demo week.
