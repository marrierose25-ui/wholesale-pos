# Round 6 handover, part 2 (checked Dec 24 2026, 23:45 Nairobi)

You finish Round 6 of wholesale_pos in one go. Read in this order:
1. docs/tasks/ROUND6-HANDOVER.md, whole. Its safety rules (section 1) and its way of working (section 3) are binding.
2. docs/tasks/ROUND6-PROMPT.md, whole. This is the spec. M1 to M14 decide money, stock and rights.
3. This file. The architect read the code after Batches 1 and 2 and ran the SQL suites on a throwaway database. Where this file and the older one differ on what is done, this file is right.

Everything is uncommitted on top of d169c26 and is the only copy. Never discard it. Do not commit, stage, push or deploy. Production Supabase must not be touched.

If you use several workers: only one may write to a file at a time, and only one may use the test database at a time.

## 1. Accepted, do not redo

R2, R4, R5, R6, R7, R8. The code of E-fix1, E-fix2, E-fix3, E-fix4, E-fix5, E-fix6, E-fix7 and E-fix10. The tablet's log lines and the labels of E-fix9. F2, F3. G4 except its test. round3_test.sql and round4_test.sql pass.

## 2. First: write down where you are

Batches 1 and 2 wrote nothing in ROUND6-PROGRESS.md, so a new chat would start again from the old state. Add one line now for every item of the handover (R1 to R8, E-fix1 to E-fix11, F1 to F3, G1 to G4, H1 to H4, I1 to I3, DOCS): done or partial, files, test and result. Keep it up to date after every item. Fill the report blocks too.

## 3. Corrections to Batches 1 and 2

C1. SQL suites: 31 passed, 5 failed. Only two files have a cause of their own. h1_void_invariants, request3_actor_authorization and request3_acceptance now fail because round5_test.sql stops before its clean-up. Do not change those three.

a) tests/round5_test.sql: three calls still use the old arguments of pos_faktur_pay (~647, ~1018, ~1029). Only the two "refused" calls were changed. A payment belongs to one faktur now (M5), so these results change on purpose, with the comment "Round 6: E4":
- ~647: 300,000 + 600,000 on r5-pay-b. All 900,000 goes to r5-pay-b as 2 rows. Its items_balance is 37,600. r5-pay-a keeps its one payment of 400,000 and items_balance 39,600.
- ~1018 and ~1029: F-1 has total 170,600 and paid 150,000, so items_balance 2,000,000 and workers_balance 60,000 in minor units. F-2 has total 937,600 and paid 900,000, so the two balances together are 3,760,000.
- Revenue 110,500,000, cash 45,000,000, bank 60,000,000 and stock stay exactly as they are.
b) tests/bulk_orders/bulk_orders_test.sql ~592: cancelling l2 is worth 2,500 (5 x 500, no workers' pay). By M9 the refund is min(2,500, paid 7,000) = 2,500, not 1,000. So items_part is 2,500, and afterwards paid is 4,500. Fix the comment above it as well. Expected drawer cash stays 6,000. Lines ~631 and ~689 still call the removed pos_bulk_order_mark_paid_step.
c) A money check was lost. The old "paid step" tests also proved that each faktur line gets its cost (unit_cost_mm = 300000). The step is gone, the cost is not: it is now stamped when the faktur is created. Put that check back in round4_test.sql and bulk_orders_test.sql, right after the faktur is created.
If another number differs from these, do not just change it. Work it out from M2, M3, M5 and M9 and write the sum in the report.

C2. The receipt still cannot show ቀሪ እቃ. Two reasons:
- Nobody fills it. sale_preview_screen.dart `_buildReceipt` (~134) never passes the list, so the table is never printed in the app.
- `_splitCollectLater` cuts a text at the first number. "Pasta 500g 10 carton" becomes item "Pasta" and quantity "500g 10 carton".
Fix: the model carries rows of (item, quantity with unit), not texts. `_buildReceipt` fills them from the sale's own lines: what is still to be collected now, that is sold minus handed over minus cancelled. Remove `_splitCollectLater`. Test: a sale with 6 of 10 taken prints 4 with its unit; an item name with a number in it prints whole; nothing left means no table.

C3. "null" can appear on screen. bulk_orders_screen.dart ~1315 prints `${pair.$2.unitLabel}`, and unitLabel can be null. Show only the number then.

C4. Wrong step name. On the customer page a faktur that was just released says "Loading", and the history says "Released" for the same faktur. One rule, in one place, used by the customer page and the history: Created; Released = released and nothing given yet; Loading = something given, not all; Finished; Cancelled. Do not add an enum value for it.

C5. The customer page does not look like mockup 11. It is still plain text under each other. Build the mockup: heading "Open fakturs"; card with number and date on the left, amount and step chip on the right, and Remaining under it when it differs from the total; the ቀሪ እቃ card on the right on a wide screen and below on a phone, with item left and quantity right.

C6. The city page's History shows the fakturs of ALL cities. It must show only the customers of that city. The city list keeps showing all.

C7. Long texts can run off the paper. `labelValueRow` in print_document.dart has no wrapping. A long customer name or giveaway reason must wrap. Also use the words of mockup 18 on the receipt: "Total (Br)", "Paid in cash", "Paid by bank", "Loan".

C8. G2 is not finished on the server. pos-api bulk_customers.ts ~80 still refuses only "walk-in", so the web can put Home/Giveaway on the faktur list. The sale edit in SQL (newest body in 20270122, ~4395) and its sync path refuse only 'walk-in' for a loan. An edit may also not change the price, the payment or the customer of a giveaway sale, and may not turn a normal sale into one with price 0. On the server, the swap of ቀሪ እቃ may not create a 0 price line. "Confirmed in round6.sql" was not enough: check each path by a test that calls it.

C9. E-fix9 on the web is missing: faktur payment, save to history, rest moved and undo write no log line there. Write them inside the SQL functions, in the same transaction, with the same four action names and the same words as the tablet. From sync write them once: check first whether the tablet's own log line already reaches the server, and do not make two.

C10. The new E-fix2b test only proves TAKE and RETURN, with one ready-made cancelled faktur. LATER is not in it, and it does not compare balance, stock or workers' pay. The full list of cases is under E-fix2 in ROUND6-HANDOVER.md.

## 4. Then, in this order

1. The tests that are still missing: E-fix1 (one row of every entity type), E-fix2 (all cases), E-fix3, E-fix4, E-fix6, E-fix7, E-fix8, E-fix9, E-fix10, E-fix11, R4, R6, R7, and the F and G tests of the spec.
2. `run_sql_suites.sh`: 0 failed before you start Phase H.
3. Phase H, whole. It changes stock, average cost and workers' pay together, so do not rush it and do not split it over workers. Section 6 of ROUND6-HANDOVER.md says what to watch.
4. Phase I. Its numbers are fixed. If one differs, the code is wrong.
5. DOCS.
6. The final check and the last message, sections 7 and 8 of ROUND6-HANDOVER.md.

If your quota is nearly used up, stop between two items, never inside one, with the progress file up to date.
