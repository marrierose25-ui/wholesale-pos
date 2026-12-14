# TASK 3.2 — E3: dashboard

Pasted verbatim from the architect (2026-12-14). Part of Phase 3: Look and feel
(dashboard, reports, history, audit log).

Replace _buildHeroBalance (huge font) and _buildMetricGrid with the kit from 3.1 (frontend/lib/features/dashboard/dashboard_screen.dart, sales_by_day_screen.dart):
1. App bar: "Dashboard" + PeriodButton (default Today). No subtitle.
2. KPI grid: Revenue, Sales count, Cash collected, Bank collected, Credit given (LOAN tenders), Credit collected (repayments). With canSeeCosts: Gross profit, Margin %, Stock loss, Net profit, Total asset (= inventoryValue total, label "Total asset"). Each tile's caption = change vs the previous equal period (e.g. "+12% vs yesterday"), only where the existing prevStats already allows it.
3. A compact bar chart of revenue per day for the selected period (max 31 bars; for Today show the last 7 days). With canSeeCosts, overlay profit as a second series. Draw it with a CustomPainter in the kit — no new chart dependency. Tap a bar → that day in sales_by_day_screen.
4. "Top items" DataList (5 rows): by revenue; with canSeeCosts, by profit.
5. Low-stock count tile linking to inventory, if the existing getLowStock is available to the user.
6. Phase 4/5 add "Waiting pickup" and "Bulk orders unpaid" tiles; leave a clearly named slot.
7. Numbers come from the Task 2.1 contract + existing getDashboardStats; no SQL in the screen. Web must show the same (CloudBackend.reporting from 2.1).
Tests: widget tests with/without cost_profit (no profit/asset tile, and the repository's profit methods are NOT called without it); period change reloads; 360 px and desktop without overflow.
