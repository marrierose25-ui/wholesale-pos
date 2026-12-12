# TASK-3.5 — CR-06: validate payment splits on both sides

- **Phase / order:** Phase 3, step 5 of 8
- **Depends on:** 3.2 (CR-03)
- **Branch:** `feature/pos-credit-multiunit`
- **Red test possible:** yes

## Goal

Reject MIXED sales without payments and loans without a customer
(CR-06 (Medium)).

**Problem (verified):** `sqflite_sale_repository.dart` (~L74–86) exempts MIXED
from payment validation; `pos_create_sale` validates payments only when the
array is non-empty and never checks `credit_customer_id`.

**State:** the native half is already implemented and covered by
`sale_payments_test.dart` (12 tests). Only the server half remains.

## Scope

1. **Native `saveSale`:** MIXED requires at least one payment row and the rows
   must sum to the sale total (existing check); any LOAN amount > 0 (whole-sale
   LOAN or a loan part of MIXED) requires a customer id that exists, is not
   deleted, in the same transaction. *(Already done — verify, do not re-implement.)*
2. **Server:** in `20270102000000_credit_sync_fixes.sql`, `CREATE OR REPLACE`
   `pos_create_sale_unchecked` (latest definition) adding the same two checks
   with clear error messages. Keep its grants exactly as `5d15666` left them
   (postgres only).

## Exact files to change

| File | What changes |
| --- | --- |
| `backend/supabase/migrations/20270102000000_credit_sync_fixes.sql` | `pos_create_sale_unchecked` gains both checks |

## Tests to add (write these first, show them failing)

1. `frontend/test/core/repositories/sale_payments_test.dart` — both cases throw
   and write nothing (no outbox row). *(Exists; confirm it still fails without
   the guard.)*
2. `backend/supabase/tests/credit/credit_sale_split_guard_test.sql` — both cases
   raise.

## Acceptance criteria

- [ ] MIXED with no payment rows raises on the server
- [ ] A LOAN part with no live customer raises on the server
- [ ] Grants unchanged (postgres only)
- [ ] full `flutter test` passes; exact counts reported
- [ ] `docs/CLOUD_SYNC.md` updated

## Out of scope

Changing the native checks (already correct).

## Open questions for the owner

None.
