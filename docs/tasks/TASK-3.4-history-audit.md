# TASK 3.4 — E4/E7/E8: history pages and the audit log

Pasted verbatim from the architect (2026-12-14). Part of Phase 3: Look and feel
(dashboard, reports, history, audit log).

Screens: features/sales/sales_screen.dart and dashboard/sales_by_day_screen.dart (sales history), inventory/purchased_screen.dart, register/register_history_screen.dart, register/cash_history_screen.dart, warehouse/warehouse_history_screen.dart, credit/credit_screen.dart, finance/finance_overview_screen.dart + finance_person_screen.dart, audit/audit_log_screen.dart, and the stock ledger section of inventory/item_detail_screen.dart.
For each: PeriodButton in the app bar (where the screen is date-based), a short KPI row (2–4 tiles that already exist as numbers on that screen), and a DataList grouped by day with a sticky date header. Row = primary (receipt no. / customer / item) over secondary (time · user · store), amounts right-aligned. Tap opens the existing detail screen — do not change detail logic.
Audit log specifically: one row per event: plain-language action ("Voided sale R-00123", "Changed price of Coca 330ml") over "time · user"; a filter chip row (All, Sales, Stock, Money, Users, Settings) mapped from existing action codes; search box. Do not change what is logged.
Subtitles (E8): across ALL screens (not only these), remove explanatory/helper text under titles, section headers, tiles and form fields. Keep field labels, validation errors and one-line empty states. List every removed string in the report so the architect can check nothing functional (e.g. an error or warning) was removed.
Rules: behaviour, queries and permissions stay exactly the same; this is presentation only. Keep existing keys used by tests, or update the tests' finders without weakening assertions.
Tests: existing tests green; each restyled screen added to screen_matrix_extra_test (360 px + desktop, light + dark).
