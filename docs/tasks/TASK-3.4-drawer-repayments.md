# TASK-3.4 — CR-05: pos_expected_cash and pos_shift_summary include repayments

- **Phase / order:** Phase 3, step 4 of 8
- **Depends on:** 3.2 (CR-03)
- **Branch:** `feature/pos-credit-multiunit`
- **Red test possible:** yes (SQL)

## Goal

Web and server drawer count debt collections (CR-05 (High)).

**Problem (verified):** `pos_expected_cash` and `pos_shift_summary` (latest
definitions in `20261227000000_sale_payments.sql` ~L2127–2237 unless a later
file replaces them — confirm) never read `credit_repayments`, while the native
`SqfliteShiftRepository` adds them. Synced repayments keep the device `shift_id`
while synced sales are re-homed onto the server shift.

## Scope

New migration `20270103000000_drawer_repayments.sql`:

1. `CREATE OR REPLACE` both functions from their latest definition, adding
   repayment cash (and bank, in the summary) for repayments whose `shift_id` is
   the shift, excluding demo users the same way sales are excluded. Match the
   native formula in `sqflite_shift_repository.dart` exactly (read it and state
   it in a comment).
2. In the `credit_repayment` branch of `pos_sync_apply` (latest definition),
   re-home the repayment onto the server shift using the same mapping the sale
   branch uses. If `pos_sync_apply` is already replaced in `20270102000000` by
   Task 3.2, put this change in that file instead and leave this file for the
   two drawer functions only.

**Must not change:** grants (keep REVOKE from PUBLIC/anon/authenticated; GRANT
to service_role, postgres as the current definition has).

## Exact files to change

| File | What changes |
| --- | --- |
| `backend/supabase/migrations/20270103000000_drawer_repayments.sql` | new — the two drawer functions |
| `backend/supabase/migrations/20270102000000_credit_sync_fixes.sql` | repayment re-homing in the `credit_repayment` branch |

## Tests to add (write these first, show them failing)

1. `backend/supabase/tests/credit/credit_drawer_repayments_test.sql` — open shift
   with opening 1000, repay 3000 cash → expected cash 4000; summary shows the
   repayment; a synced repayment with a device shift id lands on the server
   shift.
2. `frontend/test/core/repositories/credit_drawer_parity_test.dart` — the native
   counterpart of the same fixture and the same numbers.

## Acceptance criteria

- [ ] Server `pos_expected_cash` includes repayment cash
- [ ] Server `pos_shift_summary` shows repayment cash and bank
- [ ] A synced repayment lands on the server shift
- [ ] Native and server formulas agree on the same fixture
- [ ] Grants unchanged
- [ ] full `flutter test` passes; exact counts reported
- [ ] `docs/CLOUD_SYNC.md` and `docs/DATABASE.md` updated

## Out of scope

Changing the native drawer formula.

## Open questions for the owner

None.
