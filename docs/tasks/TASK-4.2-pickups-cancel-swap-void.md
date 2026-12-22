# TASK 4.2 — F1: record pickups and cancellations

Pasted verbatim from the architect (2026-12-14). Part of Phase 4: Collect later
(F1).

Contract (new PickupRepository in pos_contracts; Sqflite + Cloud implementations; pos-api actions require `pickups`, cancel/swap require OWNER):
- listWaiting({String? search}) → open collect-later sales with their lines' waiting qty (customer, receipt, sale date, item, waiting).
- recordPickup(saleId, Map<saleItemId, qtyInLineUnit>) → PICKUP rows. No stock change (stock already left at sale).
- cancelRemainder(saleId, Map<saleItemId, qty>, refundMethod) [owner] → CANCEL rows with refund_minor = that qty's share of the line's revenue (line revenue after discount share from 2.1 × qty / line qty, largest-remainder over the lines in the same call); stock comes back through a stock_operation kind 'ADJUSTMENT', source_kind 'PICKUP_CANCEL', source_id = the first CANCEL row id, ADJUSTMENT_IN movements at the line's unit_cost_mm (average updated as a stock-in at that cost, Task 1.2C). Refund: CASH → cash-out movement in the caller's open shift (required; refuse without an open shift), BANK → recorded only, LOAN → reduces the customer's balance (only if the sale had a LOAN tender, never below zero), using the same mechanism the void-refund flow (Task 3 of round 1, _recordVoidRefund) uses.
- swap(saleId, cancel lines, new sale lines, ...) [owner] → in ONE transaction: cancelRemainder with refund CASH + a new collect_later sale (same customer) paid with CASH and/or other tenders for any difference. The drawer nets out. Both receipts link via note.
Void (existing voidSale / approveVoidRequest, D8): for a collect_later sale, restore stock = line qty − already-cancelled qty, refund = sale refund − Σ refund_minor already paid; after a void the sale disappears from Waiting.
Reporting (extend Task 2.1): revenue of a sale = as before − Σ refund_minor of its CANCEL rows (counted on the SALE day, D4); cost reduced by the cancelled qty × unit_cost_mm. A PICKUP_CANCEL adjustment is NOT stock loss (source_kind set).
Inventory: show "Waiting pickup" qty per product (sum over open collect_later sales) on the inventory list and item details. Physical count = on hand + waiting pickup. Stocktake screens show both so a count isn't mistaken for a shortage.
Tests: multiple waves up to full; over-pickup rejected; cancel returns stock at sale cost and refunds the exact share; cancel without open shift (CASH) refused; LOAN refund never negative; swap nets the drawer; void after partial cancel restores and refunds only the rest (no double restore, no double refund); P&L after cancel; stocktake shows waiting; server functions mirror all of it (psql tests); cashier without `pickups` denied (deno).
