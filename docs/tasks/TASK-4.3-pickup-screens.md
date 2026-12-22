# TASK 4.3 — F1 UI

Pasted verbatim from the architect (2026-12-14). Part of Phase 4: Collect later
(F1).

1. New "Pickups" screen (nav entry gated by `pickups`): search + DataList of waiting orders (customer / receipt · date, waiting items count). Detail: lines with Ordered, Collected, Cancelled, Waiting; "Record pickup" (qty per line, default = waiting); owner-only "Cancel remainder" and "Swap" with a confirm dialog showing the refund amount; a pickup history list (date · who · qty). Print buttons come in Phase 6.
2. Auto-picklist stores: a sale whose lines draw from an auto_picklist store is saved collect_later with take-now 0 for those lines; _createAutoPicklistForSale sets picklist_items.sale_item_id; toggling a picklist item taken records a PICKUP for its waiting qty (un-toggling records nothing and is refused once a pickup exists — show a message). Both writes in one transaction. Manual picklists (no sale_id) are unchanged.
3. Dashboard tile "Waiting pickup" (number of open collect-later sales) → Pickups screen.
4. Sale details screen shows collected / waiting / cancelled per line for collect_later sales.
Tests: widget tests; auto-picklist tick → pickup row; picklist void path still cancels (round-1 PK-02 behaviour preserved).
