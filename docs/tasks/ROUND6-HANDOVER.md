# Round 6 handover: finish it in one go

You are the new implementation agent for wholesale_pos, an offline-first Flutter point of sale with a Supabase backend. Another agent built Phases A to E of Round 6 and stopped in the middle of the rest. You finish everything that is left, in ONE go: E-fix1 to E-fix11, Phases F, G, H, I and DOCS. You know nothing about this project yet, so this file tells you what to read, what is already right, what is wrong, and what is missing.

The architect read the previous agent's code on Dec 24 2026. Sections 4 and 5 are what the code really does. Trust them over ROUND6-PROGRESS.md.

## 1. Safety rules (never break these)

- Production Supabase (project ref trcthxyyuapwavzeisvm) must not be touched. Never run supabase db push, functions deploy, link, or any --linked or --project-ref command.
- NEVER run frontend/test/integration/sync_matrix_live_test.dart.
- Never put a URL, key, password or activation code in code, tests, docs or logs.
- Do not commit, stage, push or deploy. Never git reset / clean / checkout / restore. The owner commits. Always run git as `git --no-optional-locks ...`.
- ALL of Round 6 is uncommitted on top of d169c26. There is no other copy of it. Never discard, overwrite or "start clean" a changed file. Before you replace a file, read it.
- Do not format whole files. Never edit a migration of 20270122 or older. Server SQL goes only in backend/supabase/migrations/20270123000000_round6.sql.
- The SQL scripts erase the database they run on. Run them only on the local throwaway Postgres on 127.0.0.1:55432.
- Never run anything in frontend/tools/: build_release, deploy_web, verify_*, stress_* and k6 can reach live servers. You do not need them.

## 2. Read first, in this order

1. CLAUDE.md. Where it says schemaVersion 52, this round makes it 53. Section 1 of this file wins on "one go" and on not running graphify until the end.
2. docs/tasks/ROUND6-PROMPT.md, whole. This is the spec. Learn M1 to M14 by heart: they decide money, stock and rights. Rule S8 (stop after each phase) no longer applies.
3. docs/tasks/ROUND6-PROGRESS.md and docs/tasks/ROUND6-REPORT-TEMPLATE.md.
4. docs/tasks/round6-mockups/: open the pictures an item names before you build its screen.
5. This file again.

Then run `git --no-optional-locks status` and `git --no-optional-locks log -1`. HEAD must be d169c26 with many changed files. If HEAD is different or the changes are gone, stop and tell the owner.

## 3. How to work without stopping

- Order: section 4 (repairs), section 5 (E-fixes), F, G, H, I, DOCS, final check. Before each phase, read that phase in ROUND6-PROMPT.md again, plus M1 to M14.
- After every item write one line in ROUND6-PROGRESS.md: id, done or partial, files, test and its result. If your chat ends or its memory is shortened, read this file, the prompt and the progress file, and continue from the first item that is not done.
- "done" means every sentence of the item is in the code AND its named test exists and passes. Anything else is "partial", with what is missing. Several Phase E items were marked "done" and were not.
- After each phase: `flutter analyze --fatal-infos` is clean, the tests you touched pass, the report block is filled. Then go straight on. Do not wait for "next phase".
- Stop and ask only if: two sentences of the spec contradict each other on money, stock or rights; a number in Phase I looks wrong to you; or a safety rule would be broken.
- Never weaken, skip or delete a test to get green. Rule S5 says when an old expected value may change. List every old test you changed, with the reason.
- Every rule lives in more than one place. A change is finished only when you checked all of them: tablet (backend/dart/pos_local_engine), web client (pos_cloud_engine), pos-api (index.ts, module, shared/authorization.ts), SQL web path, SQL sync path, and both shells (frontend/lib/main.dart and app_shell.dart).
- SQL functions: copy the newest body, looking in round6.sql first. DROP the old signature when arguments change. Same REVOKE and GRANT. search_path = ''.
- A plpgsql error shows only when that line runs, so a clean replay proves nothing about a branch no test enters.

## 4. Repairs first: things the last pass left wrong

R1. Seven SQL suites fail (29 passed, 7 failed). The architect ran them. Only four have a cause of their own:
- tests/round3_test.sql:472 and tests/bulk_orders/bulk_orders_test.sql:393 call pos_bulk_order_mark_paid_step. Round 6 removed it (E4). Look for pos_bulk_order_pay in the same files too.
- tests/round4_test.sql:250 expects a price per customer. Round 6 removed those (E2).
- tests/round5_test.sql:682 calls pos_faktur_pay with the old arguments. The new ones are at round6.sql:~3701 (one faktur, no customer, no oldest-first).
- h1_void_invariants, request3_actor_authorization and request3_acceptance fail only because round4_test.sql stops before it cleans up its own rows. They should pass once round4 passes. Do not change these three.
Fix the four files by rule S5: a scenario about a removed feature goes or moves to the new action, with the comment "Round 6: <ID>"; every other money and stock assertion in them stays. After the first error is fixed, a next one may appear in the same file. run_sql_suites.sh hides the errors, so run the failing file directly with psql -v ON_ERROR_STOP=1 -f <file> to see them. Reset the database between full runs (the script does).

R2. The bottom of every print now says "Printed " with nothing after it. print_document.dart ~291 lost the date. Put back 'Printed ${formatPrintDateTime(generatedAt)}'.

R3. The sales receipt lost the ቀሪ እቃ list. sale_receipt_print.dart ~143 still fills `dashedText`, but print_document.dart no longer prints it, so the customer's paper only shows the heading. Print it as a small table with Item and Qty under the heading ቀሪ እቃ, as in mockup 18, then remove `dashedText`.

R4. Every Home/Giveaway sale asks "Price below cost, sell anyway?", because its price is 0 (new_sale_screen.dart `_post` ~620). Skip that check for giveaway.

R5. The server's giveaway price check never works. round6.sql ~290 reads `unit_price_minor_units`, but a synced sale line sends `unit_price_snapshot_minor_units`. Fix the key. Also refuse a payment row above 0 of any method there, not only LOAN, and give giveaway its own message instead of "Berari pays in full".

R6. The activity log writes "0 Br" when the rest of a faktur is moved. sqflite_bulk_order_repository.dart `setRestMoved` (~1409) reads the balance after the change. When moving, use the balance from before the change. When undoing, the one after it is right.

R7. Picking Home/Giveaway writes 0 in the cash and bank boxes, and they stay 0 when you change back to a normal customer. Going back must give the same boxes as a fresh sale.

R8. The two new triggers at the top of round6.sql (seed Home/Giveaway for a new shop, remove it when a shop is deleted) are fine and stay. Test that a new shop gets the customer once.

## 5. E-fixes: what is there and what is missing

Nothing below has a test yet. The last pass changed no test file at all. Write each named test and see it pass before you write "done".

E-fix1. Item sync. CODE IS RIGHT: the discount price column was named twice, now once, and an old payload without the key keeps the price.
Test (round6_test.sql, through pos_sync_apply): a new item with a discount, an edit of it, an edit without the key. All APPLIED, discount kept. Then at least one row of EVERY entity type this round's file touches.

E-fix2. Offline faktur work must not be refused by the server. A refusal from sync may stay only if the tablet refuses the same thing.
a) pay_core: closed shift accepted from sync. RIGHT.
b) take_core: ONLY HALF. The "not released" checks are open for sync, but `IF v_order.status <> 'OPEN' THEN RAISE 'Faktur is not open.'` (~3967) still refuses TAKE, RETURN and LATER on a CANCELLED faktur. From sync it must accept them. Web calls keep the rule.
c) save_core: quantity below taken, and deleting a line with taken goods, accepted from sync. RIGHT.
d) reserve_core: accepts 'bulk_orders' and 'pickups'. RIGHT.
e) save_core: an older cashier payload without rest_moved_at keeps the server's value. RIGHT.
Test, each through pos_sync_apply in one go: pay cash, close the shift, push; take 100, return 100, cancel the faktur, push; the server has take 100, then return 20 and cancel 20, push; a cashier with only 'pickups' cancels with a bank refund (faktur, reserve and refund rows); the owner sets rest moved, then an older cashier edit arrives; a cashier who tries to SET rest moved is still refused. No other REJECTED row, and balance, stock and workers' pay equal the tablet.

E-fix3. Discount switch on a saved faktur, for a cashier. CODE LOOKS RIGHT, local and SQL.
Test, local and SQL: a cashier creates, saves, turns the switch on, saves: saved price = shown price. Off again: normal price. A price the owner typed stays.

E-fix4. Wrong text in a money field. CODE LOOKS RIGHT in the faktur editor (የፊት ቀሪ) and the item wizard (Discount).
Test: type "12x" in each, the save is blocked and the message shows. Empty saves. A discount above the selling price is blocked at the field.

E-fix5. The web lost the discount price of a NEW item. CODE LOOKS RIGHT: both create functions copied, column and check added.
Test in SQL for both: the discount is stored; above the selling price is refused; without a discount it stays empty.

E-fix6. A cashier with only 'pickups' and faktur ቀሪ እቃ. CODE LOOKS RIGHT: the screen, authorization.ts, and the two web reads return only fakturs with goods left for later.
Test, native and web: that cashier sees the list, hands over, refunds by bank; cannot take a line that is not in ቀሪ እቃ, edit, release or pay. A direct call for another faktur's id gives "Faktur not found.".

E-fix7. Back for a user whose first tab is Warehouse. CODE LOOKS RIGHT: Warehouse tells both shells when a city opens or closes.
Test in the real native and the real web shell: open a city, Back = cities and still on Warehouse; Back again = first tab; a city left open does not block Back on another tab; a Warehouse-only user goes back to the cities first, in Orders and in ቀሪ እቃ.

E-fix8. Parts of E7. ONLY the open counts are done (not cancelled and not archived). STILL MISSING:
- City list and city page: ⋮ History with all archived and cancelled fakturs. The class _ArchivedFakturSource already supports it.
- An open faktur that was opened directly: tapping the customer's name opens the customer page. Today a customer with one open faktur can never reach that page.
- Customer page cards: the step names Created, Released, Loading, Finished, Cancelled, not the code name. ቀሪ እቃ quantity shows its unit. Follow mockup 11.
- "Refund what remains": "Off what remains" is pre-picked when allowed. If it is not allowed, say why.
Test each one.

E-fix9. Activity log. The tablet writes FAKTUR_PAYMENT, FAKTUR_ARCHIVED, FAKTUR_REST_MOVED and FAKTUR_REST_UNDONE in the same transaction (fix R6). STILL MISSING: the same lines from the web actions, and frontend audit_log_screen.dart knows none of the four: it only looks for names that start with BULK_ORDER, in three places (~46, ~112, ~367). Give each a readable label and the FAKTUR group.
Test: each action writes one line with the F-number, customer and amount, on the tablet and on the web.

E-fix10. Guards on history and cancelled goods. leaveForPickup is guarded, and web save can no longer raise the cancelled quantity. STILL MISSING: taking goods back (RETURN, sqflite_bulk_order_repository.dart ~1440) on an archived faktur is not refused on the tablet. It must say "This faktur is in history.", as the server does. Do not break handing over ቀሪ እቃ from an archived faktur: that stays allowed (M8).
Test both, plus the hand-over that stays allowed.

E-fix11. Missing tests, nothing done. A 20,000 bank sale with a 4,000 cash refund: Total 16,000, Bank 20,000, Cash -4,000. A 20,000 loan sale with a 4,000 cash refund. 5 Carton with 1 cancelled = 4 Carton with the same money in the items table, the product summary (local and SQL) and Profit & loss.

## 6. Phases F to I: where they stand

The spec for each is in ROUND6-PROMPT.md. This is only the state and what to watch.

PHASE F, prints. PARTLY BUILT.
- F1: the shared header is simplified and the grey fill, logo, signature and boxes are gone. Do R2 and R3. Still wrong against mockups 17 and 18: label left and value right on one line (today it is "Label: value" text), and the No. column on the receipt. Remove what nobody reads any more: the PrintHeader logo, address, phone and TIN fields, the `signatures` parameters, `dashedText`. Then open every template named in F1 and compare it with its mockup.
- F2: the labels, their order, no number and no "Items total" are right. Workers' price and የፊት ቀሪ print also when 0, Paid only above 0. `itemsTotal` in the model is now unused: remove it.
- F3: the file name fallback is there, but two warehouse lists for customers with Amharic names still get the same file name on the same day (picklist_detail_screen.dart ~298). Pass the list's number there, or the time if there is none.
- Write the F test from the spec.

PHASE G, Home/Giveaway. PARTLY BUILT.
- G1: the POS screen is mostly there (R4 and R7). Check it against mockups 02 and 04, and that the collect-later choice cannot stay on from before.
- G2: these still guard only 'walk-in' and must decide giveaway too: sqflite_sale_repository.dart ~219 and ~680, sqflite_bulk_order_repository.dart ~1063 (add to the faktur list), pos-api bulk_customers.ts ~80, sale_edit_flows.dart ~146, customers_screen.dart ~96, bulk_orders_screen.dart ~723 (the picker offers Home/Giveaway as a faktur customer), and the sale edit path in SQL (credit_customer_id 'walk-in', newest body in 20270122 ~4395) and in sync. Put the test for both ids in one helper per language, as the spec says. The swap action of ቀሪ እቃ may not create a 0 price sale for a normal customer, on the tablet or on the server.
- G3: name, chip, filter and hidden Edit are there. The receipt is not: title "Home/Giveaway" and "Free: reason", and no "Paid cash 0".
- G4: the maths is right, local and SQL: COGS shows cost minus given away, and Net profit does not change by the split. The "Given away" tile is on the screen. Missing: the Profit & loss print and the monthly report. Both must add up on paper: gross profit, minus given away, minus stock loss = net profit.
- Write the G test from the spec, local and SQL.

PHASE H, purchase void. NOT BUILT. Only one check exists ("A void is waiting for this purchase." when editing). Build H1 to H4 whole. It is the biggest and riskiest part, so watch:
- Stock, average cost, workers' pay, status and log go in one transaction, with the ids the spec gives.
- The server does it once, even when the same owner action arrives twice.
- A cashier can only ask. A payload from a cashier's device that says VOIDED or APPROVED never becomes a void.
- It is refused when a store has less left than the purchase brought, and the sales since then are listed.
- A voided purchase counts nowhere. Grep every reader of purchases in all packages, functions and SQL, and list your decision for each in the report.
- The editing check must also refuse a VOIDED purchase, on the server too.

PHASE I, numbers. NOT BUILT.
- I1: the numbers in the spec are fixed. If one differs, the code is wrong. Do not change a number to pass. If you believe a number is wrong, stop and show the sum.
- I3 must push the real outbox of that day, in order, through pos_sync_apply. A shift closed before the push must be part of it. No rejected row.

DOCS: as the spec lists them, after everything else.

## 7. Final check, after the last change

Run everything once, one folder at a time so they do not disturb each other:
1. flutter analyze --fatal-infos
2. the whole flutter test suite, except the live test
3. dart analyze and dart test in each backend/dart package
4. deno check on pos-api/index.ts, sync/index.ts and licensing/index.ts, and deno test
5. every SQL suite through run_sql_suites.sh, on the local database: 0 failed, round6_test.sql included
Give exact pass, fail and skip counts for each. If something fails, fix it and run that part again. A failure that was "there before" is still yours: say what it is and fix it.
Then run `graphify update .` once from the repo root.

## 8. Your last message

- The filled Final block of ROUND6-REPORT-TEMPLATE.md. Fill the blocks of F, G, H and I too, and replace the "Current verification" text at its end.
- Every line that is not "done", with what is missing.
- Every old test you changed or removed, with the reason.
- Your list of purchase readers from Phase H.
- Anything you are not sure about.

Do not start the Salesman prompt (round6-salesman-prompt.md). It comes after the architect checked this work and the owner committed it.
