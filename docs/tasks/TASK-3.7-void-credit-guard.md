# TASK-3.7 — CR-08: refuse a void that would leave a negative balance

- **Phase / order:** Phase 3, step 7 of 8
- **Depends on:** 3.2 (CR-03)
- **Branch:** `feature/pos-credit-multiunit`
- **Red test possible:** yes

## Goal

Voiding a partly repaid credit sale is refused (CR-08 (Medium), assumption A2).

**Problem (verified):** `voidSale` and `approveVoidRequest`
(`sqflite_sale_repository.dart` ~L510, ~L844) restore stock and mark the sale
VOID; debt counts only COMPLETED sales while repayments remain, so loan 5000,
repay 3000, void → balance -3000 with nothing in the drawer.

**State:** the native half is already implemented and covered by
`void_credit_guard_test.dart` (4 tests). Only the server half remains.

## Scope (assumption A2)

In both void paths, before voiding a sale with a loan part, compute the
customer's outstanding balance as it would be after the void, inside the same
transaction. If < 0, throw
`This sale has repayments against it. Settle the customer's balance before voiding.`
Same rule in the server void path (`pos_void_sale` and the void branch of
`pos_sync_apply` — latest definitions) in `20270102000000_credit_sync_fixes.sql`;
a synced void that violates it is rejected with a clear code and surfaced like
other rejected owner actions.

## Exact files to change

| File | What changes |
| --- | --- |
| `backend/supabase/migrations/20270102000000_credit_sync_fixes.sql` | `pos_void_sale` guard + void branch of sync apply |

## Tests to add (write these first, show them failing)

1. `backend/supabase/tests/credit/credit_void_guard_test.sql` — loan 5000, repay
   3000, void refused; loan 5000, no repayment, void succeeds; loan 5000, repay
   3000, another loan 4000 for the same customer, void of the first succeeds
   (balance stays ≥ 0).

## Acceptance criteria

- [ ] Server void refuses a sale whose void would strand repayments
- [ ] Void of an unrepaid loan still succeeds
- [ ] A second live loan keeps the balance non-negative and the void proceeds
- [ ] full `flutter test` passes; exact counts reported
- [ ] `docs/CLOUD_SYNC.md` updated

## Out of scope

Changing the native guard (already correct).

## Open questions for the owner

None — assumption A2 settles the design.
