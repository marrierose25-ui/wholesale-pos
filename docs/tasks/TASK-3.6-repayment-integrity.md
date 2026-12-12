# TASK-3.6 — CR-07 / CR-12 / CR-11: repayment integrity

- **Phase / order:** Phase 3, step 6 of 8
- **Depends on:** 3.2 (CR-03)
- **Branch:** `feature/pos-credit-multiunit`
- **Red test possible:** yes

## Goal

Cash repayments need an open shift; record the verified actor (CR-07, CR-12,
CR-11 (Medium)).

**Problems (verified):** `credit_screen.dart` (~L496–503) passes
`getActiveShift()` which can be null, and `recordRepayment` only checks that a
given shift exists, not that it is open (CR-07). The `credit_repayment` sync
branch stores `created_by` from the payload instead of the verified actor
(CR-12). `pos_record_credit_repayment` checks "not more than owed" without a
lock, so two concurrent repayments can both pass (CR-11).

## Scope

1. **Native `recordRepayment`:** if cash amount > 0, require a shift id whose
   status is `OPEN`, checked inside the transaction; otherwise throw
   `Open the register before taking cash.` Bank-only repayments need no shift.
2. In `20270102000000_credit_sync_fixes.sql`: `credit_repayment` branch sets
   `created_by` to the verified actor id; `pos_record_credit_repayment` takes
   `SELECT ... FOR UPDATE` on the `pos_customers` row before computing the
   outstanding balance.
3. **Demo/training repayments (CR-09):** exclude repayments by demo users from
   expected cash and real balances, mirroring how demo sales are excluded
   (native and server).

## Exact files to change

| File | What changes |
| --- | --- |
| `backend/dart/pos_local_engine/lib/src/repositories/sqflite_credit_repository.dart` | OPEN-shift requirement for cash; demo exclusion |
| `backend/dart/pos_local_engine/lib/src/repositories/sqflite_shift_repository.dart` | exclude demo repayments from expected cash |
| `backend/supabase/migrations/20270102000000_credit_sync_fixes.sql` | actor as `created_by`; FOR UPDATE; demo exclusion |
| `backend/supabase/migrations/20270103000000_drawer_repayments.sql` | demo exclusion in the drawer functions |

## Tests to add (write these first, show them failing)

1. `frontend/test/core/repositories/credit_repayment_shift_test.dart` — cash
   repayment with null or closed shift throws; bank-only with null shift works;
   demo repayment excluded.
2. `backend/supabase/tests/credit/credit_repayment_integrity_test.sql` —
   `created_by` equals the actor even if the payload says otherwise.
3. `backend/supabase/tests/credit/concurrency.sh` — two sessions repaying the
   full balance concurrently → one succeeds, one fails.

## Acceptance criteria

- [ ] Cash repayment needs an OPEN shift, natively and on the server
- [ ] Synced repayment records the verified actor
- [ ] Concurrent full-balance repayments cannot both succeed
- [ ] Demo repayments excluded from drawer and balances on both sides
- [ ] full `flutter test` passes; exact counts reported
- [ ] `docs/CLOUD_SYNC.md` and `docs/api` credit section updated

## Out of scope

Changing how the screen picks the shift.

## Open questions for the owner

None.
