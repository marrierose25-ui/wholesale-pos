# TASK 4.1 — F1: collect-later sales (local v46, server 20270116000000_collect_later.sql)

Pasted verbatim from the architect (2026-12-14). Part of Phase 4: Collect later
(F1).

Schema (additive):
- sales.collect_later INTEGER NOT NULL DEFAULT 0 CHECK (collect_later IN (0,1))
- new table sale_pickups: id TEXT PK, sale_id TEXT NOT NULL FK sales, sale_item_id TEXT NOT NULL FK sale_items, kind TEXT NOT NULL CHECK (kind IN ('PICKUP','CANCEL')), quantity_milliunits INTEGER NOT NULL CHECK (>0) (in the line's SMALLEST unit), refund_minor_units INTEGER NOT NULL DEFAULT 0 CHECK (>=0), refund_method TEXT NULL CHECK (refund_method IN ('CASH','BANK','LOAN')), shift_id TEXT NULL, created_by TEXT NOT NULL, created_at TEXT NOT NULL, note TEXT NULL. Append-only (never updated or deleted). Indexes on sale_id and sale_item_id.
- picklist_items.sale_item_id TEXT NULL (for 4.3).
- New feature key `pickups` ("Pickups") in kFeatures, pos-api FEATURE_KEYS and SQL.
Derived (one pos_core function, used locally and mirrored in SQL): line_out_milli = line smallest qty; collected = Σ PICKUP; cancelled = Σ CANCEL; waiting = line_out − collected − cancelled (never negative; reject writes that would make it negative).

Checkout (frontend/lib/features/sales/new_sale_screen.dart + SqfliteSaleRepository.saveSale):
1. A "Collect later" switch on the payment step. When on, each line shows "Take now" (default = full line qty, in the line's unit, 0..line qty).
2. saveSale: stock is deducted exactly as today (full line qty). In the same transaction: sales.collect_later = 1 and one PICKUP row per line with take-now > 0. All in the sale outbox payload (or child entity rows), so the server applies them atomically with the sale.
3. collect_later sales count in revenue on the sale day like any sale (nothing changes in Task 2.1 except 4.2's cancellations).
Server: columns/table with customer_id, received_at, RLS; pos_create_sale (latest definition) accepts collect_later + initial pickups; web create_sale action too.
Sync/backup: per master rule 9.
Tests: sale with take-now 0/partial/all → correct pickup rows and stock deducted once; validation (take-now > line qty rejected); outbox payload; v45→v46 upgrade on fixture; SQL apply test; deno web sale with collect_later.
