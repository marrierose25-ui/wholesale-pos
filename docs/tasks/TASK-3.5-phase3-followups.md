# PHASE 3 follow-ups

Pasted verbatim from the architect (2026-12-14). Part of Phase 3: Look and feel
(dashboard, reports, history, audit log).

S1. Screenshots, as specified in Phase 3 (390x844 and 1440x900, demo data, to C:\Users\www\round2_screens\, outside the repo, not committed). List the files.
S2. Purchased: replace its Today/This Week/This Month/Custom sheet with the shared PeriodButton (same ranges). Update purchased_screen_test finders to the PeriodButton without weakening what they assert (same ranges, same filtering results).
S3. Sales history, Register history, Warehouse history: keep the day drill-down, but render each day section as a sticky date header + DataList rows (receipt/customer over time · user, amount right) instead of a card per day; tapping a row opens the same detail as before. Keep every existing drill-down test passing; update finders only.
S4. Labels must say which profit: the dashboard chart series "Gross profit", the P&L per-day column "Net profit". Your other choices (credit sales = loan tenders, items sold in smallest units) are accepted.
S5. Run flutter build web --release -t lib/main_web.dart once (main.dart/app_shell changed).

Owner cancellation, same session (2026-12-14): S1 was explicitly canceled with
"its okay no screenshoots". No screenshots are to be generated or listed.
