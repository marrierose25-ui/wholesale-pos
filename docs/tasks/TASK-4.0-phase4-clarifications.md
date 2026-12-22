# Clarifications for Phase 4

Pasted verbatim from the architect (2026-12-14). Applies to Tasks 4.1–4.3 and
also to Phases 5 and 6.

(1) "Master rule 9" (from the master prompt, which also applies to Phases 5 and 6): every new synced table needs, in the same task:
- an id TEXT PRIMARY KEY (the pull pages by id);
- a server table with customer_id + received_at + RLS, like its siblings;
- an entry in SyncEntities (and SyncEntities.mutable if rows are ever updated; sale_pickups is append-only, so not mutable);
- a pos_sync_apply branch;
- a SyncPullApplier handler and a place in CloudSyncPuller.tableOrder AFTER its parents (sale_pickups after sales and sale_items);
- DataExporter/DataImporter coverage (backup + restore round-trip test);
- pos-api actions + Cloud* repository methods for web parity.
Missing any of these caused SYNC-01, CR-01 and DB-02 last round. If you can't find the full master prompt, ask the owner for it before Phase 5.

(2) swap, exact signature (PickupRepository, pos_contracts):
Future<SwapResult> swap({
  required String saleId,                       // the original collect-later sale
  required Map<String, int> cancelMilliunits,   // sale_item_id -> qty to cancel, in that line's BILLED unit (milliunits)
  required Sale newSale,                        // a complete Sale in exactly the shape saveSale() takes today
  required String userId,                       // must be OWNER
});
SwapResult = { int refundMinor, String newSaleId, String newReceiptNumber }.
Rules, all in ONE SQLite transaction (all or nothing):
a. Run cancelRemainder(saleId, cancelMilliunits, refundMethod: CASH) logic: CANCEL rows, stock back at the line cost (source_kind PICKUP_CANCEL), cash-out refund in the caller's open shift (refused without one).
b. Save newSale through the same internal path as saveSale (receipt number, stock deduction, cost snapshot, payments, outbox). Validate: newSale.collectLater == true; same customer_id and customer_name as the original sale; shift = the caller's open shift; its payments are ordinary tenders (CASH/BANK/LOAN), so no new tender type and no change to the sale_payments CHECK.
c. Link: every CANCEL row's note = 'SWAP:' + new receipt number; one audit row "Swapped <old receipt> -> <new receipt>, refund <amount>".
d. The drawer nets out because the refund is a cash-out and the new sale's CASH tender is a cash-in. In the UI the new sale's payment step pre-fills a CASH tender equal to refundMinor (editable) and shows the difference to pay or give back.
Server: pos-api action swap_collect_later {sale_id, cancel_lines:[{sale_item_id, quantity_milliunits}], new_sale:<the same body create_sale accepts>}, OWNER-only, one SQL transaction (a SECURITY DEFINER function calling the same cancel + create_sale internals; EXECUTE revoked from anon/authenticated). Native sync needs no new entity: the outbox carries the CANCEL rows (sale_pickups), the stock operation and the new sale as usual.
Tests: swap nets the drawer (refund 300, new sale 450 → drawer +150); swap rolls back completely if the new sale fails (e.g. out of stock); non-owner refused; different customer refused; web action does the same in one transaction.
