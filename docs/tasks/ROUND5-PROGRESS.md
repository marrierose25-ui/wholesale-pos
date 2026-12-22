# Round 5 Progress

A1: done
A2: done
A3: done
A4: done (SQL drift/negative case in round5_test.sql)
A5: done
A6: done
A7: done
A8: done
A9: done
A10: done (v51 fixture upgrade case deferred to schema snapshot pass)
A11: done
A12: done
A13: done
A14: done (SQL revenue = sales + faktur once case in round5_test.sql; reports sales pill not applicable: Sales tab lists no sale rows)
A15: done
B1: done (SQL Berari loan/delete refusal cases in round5_test.sql; Berari POS gate covers total, change allowed)
B2: done

C1: done (user-facing Faktur labels, F- prefix, S5 finder updates; sales history chip in C11)
C2: done (local order_no = MAX(order_no)+1 in save create txn; test in C4 faktur_flow)
C3: done (FakturCity entity, cities CRUD, sync/exporter/importer, pos-api, SQL sync cases in round5_test.sql, faktur_cities_round5_test 3/0)
C4-math: done (BulkOrderMath.reservedByProduct; taken ignores LATER)
C4-table: done (bulk_order_takes rebuild + _onCreate DDL, nullable stock_operation_id, LATER, triggers recreated)
C6: done (local release has no paid_step requirement; server pos_bulk_order_release copy without paid-step gate)
C4-local: done (_applyReserveDelta, CREATE/EDIT/cancelLines, _takeCore no stock, _enqueueTake, sync entity)
C4-server-table: done (ALTER bulk_order_takes stock_operation_id DROP NOT NULL, kind IN LATER)
C4-test: done (faktur_flow_round5_test cases 1-6 = 6/0; S5 updates in bulk_round4_test)
C4-reserve-core: done (pos_bulk_order_reserve_core)
C4-reserve-web: done (pos_bulk_order_reserved + pos_bulk_order_reserve_web)
C4-take-core: done (pos_bulk_order_take_core no stock, LATER, A7 note format; pos_bulk_order_line_taken ignores LATER)
C4-sync: done (sync/index.ts aliases + bulk_order_reserve branch + take branch no inline stock)
C4-api: done (postTake sends stock_operation_id: null)
C4-sqltest: done (round5_test.sql reserve_core replay, reserve_web short refusal, take moves no stock, cancel returns stock)
C5-save-create: done (server save_core CREATE stamps checked_at/cost, forced price, web reserve)
C5-save-edit: done (server EDIT released-only for non-owner, no paid-step gate, cashier price forced)
C5-save-web-reserve: done (v_before captured, pos_bulk_order_reserve_web on web path only)
C5-cancel-lines: done (server copy with v_before + reserve_web)
C7-schema: done (local group_id + BulkOrderPayment.groupId; server ALTER in round5.sql)
C7-pay-core: done (pos_bulk_order_pay_core inserts group_id; pos_bulk_order_json carries group_id)
C7-contract: done (payFaktur on BulkOrderRepository)
C7-local: done (_insertPaymentRow extraction + payFaktur oldest-first split + FAKTUR_PAYMENT audit)
C7-server: done (pos_faktur_pay)
C7-api: done (pos-api faktur_pay + authorization.ts owner-only + cloud repo payFaktur)
C7-test: done (faktur_flow_round5_test payment cases 7-8)
C7-sqltest: done (round5_test.sql pos_faktur_pay oldest-first split + overpay/full refusals)
C8: done (BulkOrderMath previousBalance/paidTowardPrevious/previousWithBalance/statement; bulk_order_math_round5_test 1/0)
C9: done (isLeftForPickup/leftForPickup, fulfilment/step Finished, hasPickupLeft, local leaveForPickup, server take_core LATER, pos-api bulk_order_leave_for_pickup + authorization, cloud repo; faktur_flow_round5_test case 9)
C10: done (credit bulk debt removed local + server pos_credit_customer_balances copy, customer_balances.dart, customer_credit_screen.dart, listBulkCustomers owed/openOrders from fakturs, delete customer faktur guard local + sync + pos-api; faktur_not_credit_round5_test 1/0, S5 credit tests updated; SQL case in round5_test.sql)
C11: done (SaleScreensDeps.bulkOrders wired in both shells, SaleHistorySource.load/fakturEntry/summarize/open, HistoryFilter('faktur'); sales_history_faktur_round5_test 1/0)
C12: done (FAKTUR print layout, M7 previous balance/paid split/remaining, print_templates_test Previous balance expectation)
C-fix1: done (local cancelLines only CANCELLED when quantitiesMilliunits == null and nothing taken; faktur_flow_round5_test 5b covers status OPEN, +10 stock, revenue 40x)
C-fix2: done (pos_bulk_order_reserve_core accepts deleted lines for reserve IN; round5_test.sql edit-removes-line case)
C-fix3: done (print Paid row label = paid caption, value = statement.paid; editor print passes customer fakturs and no remainingMinor; print_templates_test paid amount + Grand-Paid=Remaining)
C-fix4: done (user-facing Bulk order labels replaced with Faktur in register_kit, audit_log, monthly_report_print, warehouse, bulk_orders, editor; grep leaves only comments/identifiers)
C-fix5: done (credit statement Open bulk orders section/model removed; customer_credit_screen._statement passes COMPLETED creditSales with loan - cancel credit amount)
D1: done (Faktur sale cities screen: +/- pills, search, summary, city cards with customer/open faktur/owed, owner rename/delete, New faktur picker, Refresh)
D2: done (city customers table with number/open fakturs/last faktur/owed, Add customer, row Prices/Move/Remove, total owed footer)
D3: done (Add customer dialog: city select, CustomerTypeAhead without walk-in, disabled Already in city, new customer flow)
D4: done (customer faktur page: payment chip, KPIs, day cards with faktur/payment/owed-after, payment groups, print newest, Record payment, New faktur)
D5: done (create editor: fixed customer, store gate, empty qty/hint 0, read-only price, M7 totals, Create faktur caption; faktur_editor_round5_test 2/0)
D6: done (faktur detail: item status, line price/cancel/quantity menu, M7 totals, steps, Mark paid Full/Partial dialog, Release, Remove release, Cancel faktur)
D7: done (customers list sub-line "{phone} · Faktur · {City}" for faktur customers; credit Owes unchanged)
D-fix1: done (store fixed after create, local + server; faktur_flow_round5_test + round5_test.sql)
D-fix2: done (cancel tries first, then asks Cash/Bank and retries; flow test + editor widget test)
D-fix3: done (cashier edit keeps the owner's price, local + server; flow test + round5_test.sql)
D-fix4: done (minimum quantity compares with taken only; flow test)
D-fix5: done (Berari name in the sales tests; other tests left outdated by Phases A-C updated, see report)
D-fix6: done (Already in {own city}, addBulkCustomer refuses a duplicate; faktur_customer_page_round5_test)
D-fix7: done (Move/Remove in the customer page menu, page shows the new city; faktur_customer_page_round5_test)
D-fix8: done (day totals, Cleared/Paid toward, Refund; faktur_customer_page_round5_test)
D-fix9: done (print phone/number, Faktur file name, newest not cancelled)
D-fix10: done (reload after refusal, step count, stock-short sum, shared pay dialog, comment)
B1-change: done (owner decision Dec 22: Berari has a fixed name; rename removed from the app, refused by the database and pos-api, ignored by sync; upgrade and old backups always end as Berari)
Phase E approved by the owner Dec 22.
OPEN for the schema snapshot pass at the end of the round: 20 tests that need the v52 snapshots (schema_characterization_test 1, historical_fixture_migration_test 19).
C4 note: server pos_bulk_order_take_core copy must write the A7 note format ('F-00012 · item qty' / 'Return F-00012 · item qty'), same as local _takeCore.

E1: done (separate queues, search and pickup-aware filtering)
E2: done (give detail, pickup actions and line menus)
E3: done (daily TAKE history entries and Faktur filter)
E test: 0/1 passed per run (3 attempts). First final assertion found two Almaz texts. Second added a LATER-row check (passed) and attempted to dismiss the success card. Third used popUntil first route; the final assertion still found two Almaz texts. Stopped per owner instruction. Analyze not run.
E verification: done (warehouse_round5_test 1/0; analyze exit 0 after fixing two findings; queue remounted after LATER write).
E final: done (all live lines shown on Faktur cards; warehouse test 1/0 and analyze exit 0 after final change).
E-fix1: done (hide fully cancelled lines)
E-fix2: done (step labels and faktur detail title)
E-fix3: done (phone row status)
E-fix4: done (warehouse-only TAKE history with units)
E-fix5: done (Faktur wording)
E-fix6: done (warehouse suite 19 passed / 0 failed; updated six old finders/navigation and added SQLite coverage)
F1: done (Normal/Faktur pickup queues, search, history and shell wiring)
F2: done (faktur hand-over detail, print and timestamped history)
E fixes/F verification: done (warehouse 19/0; combined warehouse and pickups 30/0; analyze exit 0 after three brace fixes).
F-fix1: done by the architect (Pickups and warehouse history ask for fakturs only when the user has bulk_orders or bulk_orders_take; authorization.ts untouched)
F-fix2: done (pickup lines only, including print)
F-fix3: done (join nonempty phone and city)
F-fix4: done (worker name in model, local query and SQL JSON; other-user test added)
F-fix5: done (combined chronological history)
F-fix6: done (date parameter wired locally and remotely; 45-day test added)
F-fix7: done (reload failure clears busy state and the typed quantities)
F-fix8: done (pills above search)
G0: done (shared day layout, reactive phone day, embedded mode and summaries)

G1: done (credit activity and stock history moved; audit log moved by the architect).
G-fixes by the architect: stock history Before/After stay right under a type or date filter, days show only when complete, quantity is signed; day Borrowed leaves out cancelled goods; the chosen day survives a reload; a failed reload keeps the history list; Today/Yesterday use shop time.
G verification: 175 passed / 0 failed in the requested existing functional folders; audit folder absent. Analyze initially reported 5 findings, corrected; final exit 0.

H1: done by the architect (bundled NotoSansEthiopic is the fallback font of the whole theme, buttons, inputs and list rows included).
H-fix: done by the architect (history cards show quantities and amounts on the right edge, as in mockup 10).
H verification: features + core/history + core/theme + architecture 762 passed / 0 failed; analyze exit 0.

I1: done by the architect (reconcile_round5_test 6/0, every expected number matched).
I2: done by the architect (server gives the same faktur numbers; SQL suites 35/0).
Snapshots, v51 upgrade test, demo seed, docs: done by the architect.
Final run: flutter 1672 passed / 1 skipped / 0 failed; analyze exit 0; pos_core 92/0; deno check exit 0, deno test 170/0; web release build ok. ROUND 5 COMPLETE.
