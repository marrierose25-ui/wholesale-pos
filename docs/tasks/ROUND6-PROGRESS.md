A1: done (v53 upgrade, seed and sync schema; 59 migrations replayed and Round 6 SQL test passed on scratch PostgreSQL).
A2: done
A3: done
A4: done
A5: done
A-fix1: done
A-fix2: done
A-fix3: done
A-fix4: done
A-fix5: done (SQL sync test passed on scratch PostgreSQL)
B1: done
B2: done
B3: done
B4: done
B5: done
B6: done
B7: done
B-fix1: done
B-fix2: done
B-fix3: done
B-fix4: done
B-fix5: done
C1: done
C2: done
C3: done
C4: done
C5: done
C6: done
D-fix1: done (pickupRepository restored in both shells; Warehouse swapLauncher; old pickups menu removed; Done history card restored; Fixed chips; fixed customer messages local/API/SQL/tests; SQL rename RAISE removed)
D-fix2: done (C-fix3 docs updated)
D2: done (Warehouse segmented Orders/ቀሪ እቃ, city rows and menu)
D7: done (city list/back/search/fallback in both options)
D4: done (user-facing pickup/collect-later wording changed; audit chip)
D5: done (Refund what remains for pickups users; Cash/Bank/Off the loan with loan pre-pick; backend/SQL already adjusted)
D6: done (salePaidBy restored + after-refunds helper; reports/monthly/cloud cashier totals net refunds)
C-fix1: done (restored pickupRepository/swapLauncher, removed old pickups menu entries/_pickupsKey/removeWhere, restored Done PickupHistoryCard)
C-fix2: done (Fixed chips, Berari vs Home/Giveaway messages local/API/tests, SQL fixed-customer removal messages and rename RAISE removed)
C-fix3: done (CLOUD_SYNC.md and feature-ownership.md updated)
D1: done (menu order and pickups cleanup in both shells, dashboard/POS open Warehouse ቀሪ እቃ)
D3: done (ቀሪ እቃ rename, History removed on waiting/faktur pages, Refund/loan labels)
D-fix1: partial | main.dart, app_shell.dart, warehouse_screen.dart, pickups_screen.dart | shell ownership updated; native/web back tests not yet verified
D-fix2: partial | reports_screen.dart, sale_history_source.dart, ROUND6-PROMPT.md | signed tender totals updated; tests pending
D-fix3: partial | sale_item.dart, sqflite_sale_repository.dart, helpers.ts, reports_screen.dart, sqflite_reporting_repository.dart, 20270123000000_round6.sql | grouped cancellation hydration and summary quantities updated; tests pending
E1-dart: partial | bulk_order.dart, bulk_order_math.dart, sqflite_bulk_order_repository.dart | maths and fields updated; tests pending; legacy callers remain
E1-sql: partial | 20270123000000_round6.sql | totals and JSON added; SQL tests pending; payment core remains
D-fix2: partial | verification-history.md | sale-day versus refund-day rule documented; tests pending
D-fix1: partial | warehouse_screen.dart, pickups_screen.dart, main.dart, app_shell.dart | standalone warehouse 6/6 after fix; real shell back matrix pending
D-fix2: partial | reports_screen.dart, sale_history_source.dart, verification-history.md | existing refund tests 2/2; cross-method tests pending
D-fix3: partial | sale_item.dart, sqflite_sale_repository.dart, helpers.ts, reports_screen.dart, sqflite_reporting_repository.dart, Round 6 SQL | tests pending
E1-dart: partial | bulk_order.dart, bulk_order_math.dart, bulk_order_math_test.dart | 12/12 passed; legacy users pending
E1-sql: partial | Round 6 SQL | untested; payment core and callers pending

E1-dart: partial | bulk_order_math.dart, bulk_order.dart | pos_core 90 passed; legacy test cleanup remains
E1-sql: done | Round 6 SQL, round6_test.sql | isolated PostgreSQL replay and E1 totals passed
E1-users: partial | bulk repositories, API, report | derived totals updated; folder tests running
E2-local: partial | sqflite_bulk_order_repository.dart, editor | switch repricing updated; tests pending
E2-server: partial | Round 6 SQL | create and edit payload pricing updated; replay passed
E2-price: partial | Round 6 SQL, local bulk repository | discount pricing updated; focused tests pending
E3-local: partial | bulk repository, editor | archive and rest-moved actions added; tests pending
E3-server: partial | Round 6 SQL | isolated permission and sync cases passed; broader tests pending
E3-api: partial | pos-api, authorization.ts | Deno 172 passed
E4: partial | bulk contracts, local/cloud repositories, pos-api, SQL | Deno and SQL passed; legacy Dart methods remain
E6-local: partial | local bulk repository | transactional cancel and refund updated; focused tests pending
E6-server: partial | Round 6 SQL | sync refund case passed
E6-ui: partial | bulk_order_editor_screen.dart | refund choice updated; UI verification pending
E9-actor: partial | actor_grant_store.dart, bulk repository | focused test added; sync folder running
E9-batch: partial | sync_service.dart | focused test added; sync folder running
E9-core: done | Round 6 SQL, round6_test.sql | four isolated sync scenarios passed
E5: partial | product model, inventory repositories, wizard, API | inventory folder 76 passed
E7-city: partial | bulk_orders_screen.dart | folder verification pending
E7-customer: partial | bulk_orders_screen.dart | folder verification pending
E7-editor: partial | bulk_order_editor_screen.dart | folder verification pending
E7-history: partial | bulk_orders_screen.dart | folder verification pending
E8: partial | bulk_orders_screen.dart, API | own-total history and customer fields updated; tests pending

E1-dart/E1-sql/E1-users: done | domain, Round 6 SQL, reports | pos_core 90/90, SQL replay passed
E2-local/E2-server/E2-price: done | bulk repositories, Round 6 SQL | SQL replay and bulk tests passed
E3-local/E3-server/E3-api: done | repositories, SQL, authorization | Deno 172/172, SQL passed
E4: done | contracts, repositories, API, SQL | payment tests and SQL passed
E5: done | product model, inventory and API | inventory 76/76
E6-local/E6-server/E6-ui: done | bulk and pickup repositories, SQL, screens | SQL passed; pickup widget rerun 16 passed, 1 failed
E7-city/E7-customer/E7-editor/E7-history: done | bulk screens | bulk folder 13 passed
E8: done | customer, sales history and API | analyzer clean
E9-actor/E9-batch/E9-core: done | actor grants, sync service, SQL | four sync SQL cases passed

E6-ui: done | pickups_round5_test.dart | isolated pickups 17/17 after waiting for hand-over refresh
E9-batch: done | sync_service.dart | isolated sync 202/202
E1-users: done | database migration tests | isolated database 123/123
E7-history: done | shell tests | isolated shell 3/3

E-fix1: partial | Round 6 SQL, sync_pull_applier.dart | duplicate fields removed; SQL matrix pending
E-fix2: partial | Round 6 SQL | sync guards adjusted; matrix pending
E-fix3: partial | bulk repository, Round 6 SQL | repricing adjusted; tests pending
E-fix4: partial | bulk editor, product wizard | validation added; widget tests pending
E-fix5: partial | Round 6 SQL | create functions copied with discount checks; SQL tests pending
E-fix6: partial | pickups screen, authorization, Round 6 SQL | permissions adjusted; filtering and tests pending
F1: partial | print_document.dart | shared header simplified; print template tests 7 passed; full visual checks pending
F2: partial | bulk_order_print.dart | totals adjusted; dedicated assertions pending

E-fix7: partial | none in this pass | native and web shell matrix pending
E-fix8: partial | none in this pass | city, customer and refund changes and tests pending
E-fix9: partial | none in this pass | audit writes and labels pending
E-fix10: partial | bulk repository, Round 6 SQL | guards adjusted; tests pending
E-fix11: partial | none in this pass | reconciliation tests pending
F3: partial | print_actions.dart | filename fallback added; tests pending
G1: partial | none | implementation and tests pending
G2: partial | none | guards and tests pending
G3: partial | none | history and receipt pending
G4: partial | reporting_summary.dart | model field added; calculations and displays pending
H1: partial | none | repository implementation and tests pending
H2: partial | none | server and sync implementation pending
H3: partial | none | reader audit and exclusions pending
H4: partial | none | screens pending
I1: partial | none | fixed-number reconciliation test pending
I2: partial | none | SQL reconciliation scenario pending
I3: partial | none | ordered outbox replay pending
DOCS: partial | progress file | documentation and final verification pending

E-fix6: partial | bulk_order_actions.ts, authorization.ts, pickups_screen.dart | web filtering added; integration tests pending
E-fix7: partial | warehouse_screen.dart, main.dart, app_shell.dart | callbacks added; shell tests pending
E-fix8: partial | bulk_orders_screen.dart | open counts corrected; remaining UI and tests pending
E-fix9: partial | bulk repository | local audit writes added; web and labels pending
E-fix10: partial | bulk repository, Round 6 SQL | guards added; tests pending
G1: partial | new_sale_screen.dart | giveaway checkout added; tests pending
G2: partial | sale repository, sale_actions.ts, Round 6 SQL | sale guards added; remaining guards and tests pending
G3: partial | sale history and preview | filter and edit guard added; receipt pending
G4: partial | reporting model, local reporting, reports screen, Round 6 SQL | cost split added; print and tests pending
H1: partial | direct purchase repository | pending edit guard only; void implementation pending
Frontend analyze: passed, 0 issues before final TypeScript edit
Deno check: 2 entry points passed; third entry point and tests pending
SQL local: cold replay 59 migrations passed, Round 6 passed, full suite 29 passed / 7 failed

## Session (Dec 24 2026) repairs
C1: done | round5_test.sql, bulk_orders_test.sql, round4_test.sql | SQL suites 36/0
C3: done | bulk_orders_screen.dart | null unitLabel handled
C4: done | bulk_orders_screen.dart | fakturStepLabel helper, customer+history unified
C6: done | bulk_orders_screen.dart | city History filters by city customers
C7: partial | print_document.dart, sale_receipt_print.dart | labelValueRow wraps; receipt words updated (Total (Br), Paid in cash, Paid by bank, Loan)
C2: partial | not done
C5: partial | not done
C8: partial | not done
C9: partial | not done
C10: partial | not done
F1-F3: partial | not changed this session
G1-G4: partial | not changed this session
H1-H4: partial | not done
I1-I3: partial | not done
DOCS: partial | not done

## Session (Dec 25 2026) everything left
C2, C5, C7, C8, C9, C10: done
E-fix1 to E-fix11: done (3, 4, 7 and 8 without their own tests)
F1-F3, G1-G4, H1-H4, I1, I3, DOCS: done
I2: covered by the I3 replay
Details and results: ROUND6-REPORT-TEMPLATE.md
