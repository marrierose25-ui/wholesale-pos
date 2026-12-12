# TASK-3.3 — CR-04: deleting a debtor is refused; zero-balance delete is owner-only

- **Phase / order:** Phase 3, step 3 of 8
- **Depends on:** 3.1 (CR-02), 3.2 (CR-03)
- **Branch:** `feature/pos-credit-multiunit`
- **Red test possible:** yes

## Goal

Nobody can delete a customer who owes money (CR-04 (High), assumption A1).

**Problem (verified):** `SqfliteCreditRepository.deleteCustomer`
(`sqflite_credit_repository.dart` ~L108–119) soft-deletes with no actor, role or
balance check. pos-api `delete_credit_customer` (`credit_actions.ts`
`deleteCreditCustomer` ~L142) is gated only by the `pos` feature
(`authorization.ts` ~L73).

## Scope (assumption A1)

1. Contract change in `pos_contracts` `CreditRepository`:
   `Future<void> deleteCustomer(String customerId, {required String actorUserId});`
   Update every implementation (Sqflite, Cloud) and caller (`credit_screen` /
   `customers_screen`).
2. **Native:** inside the transaction, load the actor; refuse unless role is
   owner and active; compute outstanding with the existing
   `customerDebtMinorUnits` logic inside the same transaction; refuse if not 0
   with message `This customer still owes money. Settle the balance first.`
   Only then soft-delete and enqueue.
3. **pos-api:** add `delete_credit_customer` to `OWNER_ONLY` (remove its feature
   entry); in `deleteCreditCustomer` compute outstanding server-side (same
   formula as the credit list) and return `{ok:false,error:...}` 409 if not 0.
4. **Sync** (in `20270102000000_credit_sync_fixes.sql`): the `pos_customer`
   branch rejects a delete (`deleted_at` set) from a non-owner actor or when
   outstanding is not 0.
5. **UI:** hide/disable the delete action for non-owners; show the message on
   refusal. No layout change beyond that.

## Exact files to change

| File | What changes |
| --- | --- |
| `backend/dart/pos_contracts/lib/src/repositories/credit_repository.dart` | `deleteCustomer` gains `{required String actorUserId}` |
| `backend/dart/pos_local_engine/lib/src/repositories/sqflite_credit_repository.dart` | actor role check + in-transaction zero-balance check |
| `backend/dart/pos_cloud_engine/lib/src/repositories/credit/cloud_credit_repository.dart` | pass `actor_user_id` in the call body |
| `frontend/lib/features/credit/credit_screen.dart` | pass `currentUser.id`; hide delete for non-owners |
| `frontend/lib/features/customers/customers_screen.dart` | gain `currentUser`; pass `currentUser.id`; hide delete for non-owners |
| `frontend/lib/app_shell.dart` | pass `currentUser: user` to `CustomersScreen` |
| `frontend/lib/main.dart` | pass `currentUser: user` to `CustomersScreen` |
| `backend/supabase/functions/pos-api/shared/authorization.ts` | `delete_credit_customer` moves to `OWNER_ONLY` |
| `backend/supabase/functions/pos-api/modules/credit/credit_actions.ts` | outstanding check + 409 |
| `backend/supabase/migrations/20270102000000_credit_sync_fixes.sql` | `pos_customer` branch delete guard |

## Tests to add (write these first, show them failing)

1. `frontend/test/core/repositories/credit_repository_test.dart` — cashier delete
   throws; owner delete with debt throws; owner delete with zero balance
   succeeds and enqueues.
2. `backend/supabase/functions/pos-api/tests/router_test.ts` — cashier gets 403;
   owner with debt gets 409.
3. `backend/supabase/tests/credit/credit_delete_guard_test.sql` — a synced
   delete from a cashier is rejected.

## Acceptance criteria

- [ ] Native: cashier delete refused, debtor delete refused, zero-balance owner
      delete succeeds and writes the outbox row in the same transaction
- [ ] Server: cashier 403, owner with debt 409
- [ ] Sync: cashier-originated delete and debtor delete both rejected
- [ ] `flutter analyze --fatal-infos` exits 0
- [ ] full `flutter test` passes; exact counts reported
- [ ] `feature-ownership.md` owner-only list and `docs/api` credit section
      updated

## Out of scope

Restoring a deleted customer; changing who may *create* customers.

## Open questions for the owner

None — assumption A1 settles the design.
