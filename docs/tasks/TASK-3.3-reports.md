# TASK 3.3 — E6: reports

Pasted verbatim from the architect (2026-12-14). Part of Phase 3: Look and feel
(dashboard, reports, history, audit log).

Rebuild as (frontend/lib/features/reports/reports_screen.dart, currently DataTable + ChoiceChips): app bar "Reports" + PeriodButton; PillTabBar with: Sales | Purchases | Inventory | Profit & Loss | Credit (Bulk orders is added in Task 5.4).
- Sales: KPI tiles (Total sales amount, Items sold, Sales count, Credit sales, Top customer) + DataList per product (name / SKU, Qty, Amount) + a "By cashier" section (existing getCashierPerformance).
- Purchases: KPIs (Total purchased, Lines, Most bought) + DataList per product (name / SKU, Qty, Amount) from direct purchases + receipts.
- Inventory: KPIs (Most sold, Most bought; with canSeeCosts: Stock value, Highest value item) + DataList per product (name / SKU, On hand, with canSeeCosts: Avg cost, Value).
- Profit & Loss (tab hidden without canSeeCosts): tiles Revenue, Cost, Gross profit, Stock loss, Net profit, Margin; DataList per day (date, revenue, profit) and per item (name / SKU, revenue, cost, profit); stock losses list.
- Credit: tiles Total owed, Customers owing; DataList per customer (name / phone, owed, last payment date).
Each tab loads lazily when first opened and keeps its data until the period changes. The video showed blank tabs with a spinner while loading: use a small inline progress indicator inside the tab, never a full-screen blank page. No explanatory text anywhere.
Web parity: every number comes from contract methods implemented by both backends.
Tests: each tab renders from a fake repository; P&L tab hidden without the permission; period change reloads only the visible tab; no overflow at 360 px.
