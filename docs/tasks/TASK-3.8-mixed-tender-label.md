# TASK-3.8 — CR-13: sales-by-day and sale details use payment splits

- **Phase / order:** Phase 3, step 8 of 8
- **Depends on:** 3.5 (CR-06)
- **Branch:** `feature/pos-credit-multiunit`
- **Red test possible:** yes

## Goal

Reports show MIXED cash and bank correctly (CR-13 (Low)).

**Problem:** `sales_by_day_screen.dart` (~L336–341) and `sale_details.dart`
(~L137) label MIXED sales by `payment_method` and drop their cash/bank parts.

## Scope

Read the sale's `sale_payments` (through the existing repository method; add a
read method to the contract only if none exists) and show cash / bank / loan
parts. Text change only; no layout or styling change.

## Exact files to change

| File | What changes |
| --- | --- |
| `frontend/lib/features/dashboard/sales_by_day_screen.dart` | tender text from `sale.payments` |
| `frontend/lib/features/sales/sale_details.dart` | tender text from `sale.payments` |

## Tests to add (write these first, show them failing)

1. `frontend/test/features/sales/mixed_tender_label_test.dart` — widget tests
   with a MIXED sale 1000 cash + 500 bank + 300 loan show all three amounts.

## Acceptance criteria

- [ ] A MIXED sale shows its cash, bank and loan parts in both surfaces
- [ ] Single-tender sales read exactly as before
- [ ] `flutter analyze --fatal-infos` exits 0
- [ ] full `flutter test` passes; exact counts reported
- [ ] `docs/architecture/feature-ownership.md` updated if ownership moved

## Out of scope

Changing the checkout screen; adding new report columns.

## Open questions for the owner

None.
