# Round 3 Finish Progress

Status: implementation complete; verification recorded. One line per item.

## Screens
- S1 Login + Activation: done — shared AuthFrame, shop name loader, KitTextField keys, showResult errors; auth tests pass.
- S2 Reports: done — 8 tabs, KPI tiles, previous-period comparison, payment bar, ranked cards; narrow-screen overflow fixed and matrix passes.
- S3 Prints: done — shared document chrome, sale/bulk/day-report/pickup/purchase/credit/monthly templates; print widget tests pass.

## Gaps
- G1 pos-api get_sale_revisions + register alias: done — tenant-scoped owner-or-cashier action; Deno test passes.
- G2 local listRegisterDays Addis day: done — UTC+3 grouping; boundary test updated to 20:30/21:30 UTC and passes.
- G3 editSale quantity_text unit: done — local and SQL core write the billed unit; SQL round3 assertions pass.
- G4 pickups cancel/swap at warehouse: done — local release and SQL cancel core reduce untaken warehouse lines; SQL round3 assertions pass.
- G5 To take nav badge: done — live count in both shells, mobile pill, drawer and sidebar.
- G6 inventory sort + summary line: done — alphabetical ordering and owner-only stock value summary.
- G7 stock operations KitCard styling: done — Adjust/Transfer use KitCard, KitSelect, KitTextField and big BusyButton.
- G8 renameStore: done — contract/local/cloud/pos-api + owner UI with duplicate check and audit.
- G9 purchase reference DP- kept: n/a (kept).
- G10 bulk order save quantity regression: done — editor keeps cancelled quantity; test passes with fakes.
- G11 SnackBar sweep: done — result SnackBars replaced with showResult; informational log-path SnackBar kept.
- G12 shell sidebar restyle: done — white panel, selected green pill, badges in both shells.

## Tests
- T1 rewrite broken tests: partial — analyzer clean; auth, print-widget, register-day, bulk-order, screen-matrix and the three stale files now pass. 116 pre-existing expectation mismatches remain (purchased 20, stock ops 12, pos inventory sale 12, warehouse smoke 12, inventory UI 11, new purchase 9, pickups 7, small-screen/dashboard/reports/others) — same scenarios, old chrome finders.
- T2 new widget tests: done — 15 assertions covering all redesigned areas plus the day-report document; all pass.
- T3 screen matrix extra: done — Login, Activation and Reports at all sizes/themes; Reports overflow fixed; all pass.
- T4 E2E flow test: done — sell → edit → cash movement → collect later → cancel → bulk order → drawer/stock; passes.
- T5 server tests: done within reach — Deno round3 actions 7 passed; targeted cold replay of 56 migrations + round3 SQL 44 PASS, 0 fail; full `run_sql_suites.sh` blocked by Docker daemon being down at run time.

## Docs
- done — user guide `round3-guide.md`, API docs for `get_sale_revisions`/`renameStore`/register aliases, feature ownership, manual QA walkthrough, DB notes, verification history with exact counts.

## Takeover
- `test/features/users/add_user_dialog_small_screen_test.dart`: green (4 passed) — `'Username'` -> `'Phone Number'`
- `test/features/users/users_screen_demo_test.dart`: green (2 passed) — imported `ui_kit.dart`, `'Permissions'` removed from menu, `'Edit phone'` -> `'Change phone number'`, `'Delete Account'` -> `'Delete account'`
- `test/features/shell/fab_hero_tags_test.dart`: green (1 passed) — asserted no `FloatingActionButton` remains and no duplicate `Hero` tags in `IndexedStack`
- `test/features/inventory/item_detail_price_test.dart`: green — `'Profit And Loss'` -> `'Profit & loss'`
- `test/features/dialogs_small_screen_test.dart`: green (4 passed) — `finance_add_entry`, `− Debit`, `movement_amount`, `movement_reason`, `'Save debit'`
- `test/features/register/register_screen_phone_test.dart`: green (2 passed) — updated labels + fixed real `TextEditingController` disposed bug in `lib/features/register/register_kit.dart` (`_NewMovementDialog` StatefulWidget)
- `test/features/reports/reports_redesign_test.dart`: green (4 passed) — `'Profit & loss'`, updated KPI labels (`Revenue`, `Sales count`, `Average purchase`, `Items low`, `COGS`, `Stock loss`, `Owed now`, `1 customer owing`), `getSalesCalls` 2/4 and `profitSummaryCalls` 2/4 for previous-period comparison + owner Profit KPI
- `test/features/navigation/back_button_test.dart`: green (1 passed) — nav-tab `SalesScreen` has `showBack: false`, pushed `NewSaleScreen` has `showBack: true` and pops cleanly via `maybePop`
- `test/features/sales/sales_screen_phone_test.dart`: green (1 passed) — embedded `NewSaleScreen`, `pos_store_select`, `pos_search_store-1`, `QtyStepper`, `Next: payment`, `pos_cash`, `pos_note`, `Complete sale`
- `test/features/sales/sale_dialog_small_screen_test.dart`: green (2 passed) — embedded `NewSaleScreen` keys (`pos_store_select`, `pos_search_store-1`, `QtyStepper`, `pos_note`, `Next: payment`, `Complete sale`)
- `test/features/theme_device_matrix_test.dart`: green (both overflows fixed) — `lib/core/history/history_card.dart` (`_LineRow` qty `Flexible` + amount `FittedBox`), `lib/features/finance/finance_overview_screen.dart` (`_personCard` `pendingTotal` `Flexible` + `FittedBox`)
- `test/features/sales/sales_payment_methods_test.dart`: green (4 passed) — embedded `NewSaleScreen`, `pos_store_select`, `pos_search_store-1`, `QtyStepper`, `customer_change` + `CustomerTypeAhead`, `pos_cash`, `pos_bank`, `pos_note`, `Complete sale`; blocker test checks disabled `BusyButton` + walk-in credit hint at `960x844`
