# TASK 3.1 — UI kit for data screens (UI only, plus widget tests)

Pasted verbatim from the architect (2026-12-14). Part of Phase 3: Look and feel
(dashboard, reports, history, audit log).

Create frontend/lib/core/theme/data_kit/ (exported from one file) using AppDesign tokens (core/theme/app_design.dart), light and dark:
- PillTabBar: horizontally scrollable pill tabs; the selected pill is filled with the primary colour; keeps its scroll position; keyboard/a11y semantics.
- PeriodButton: compact calendar-icon button for the app bar's right side → sheet with Today, Yesterday, This week, This month, Last month, Custom range. Emits a DateRange in business days. One shared PeriodController so tabs on a screen share the period.
- KpiTile: small rounded tile: icon in a soft tinted circle + label (12–13 px), value (18–20 px, semibold, tabular figures), optional caption (11–12 px, muted). Grid of 2 on phones, 4+ on wide screens (LayoutBuilder, not platform checks).
- DataList: rows with a primary text plus a muted secondary line (e.g. item name over SKU), 1–3 right-aligned numeric columns with column headers, hairline dividers, sticky header row, lazy (ListView.builder) for long lists, tap → detail.
- AmountText: formats minor units with MoneyUtils, tabular figures, negative in the error colour.
- EmptyState: one short line, no illustration, no paragraph.
- A `SectionCard` with a title only (no subtitle parameter at all, so subtitles can't creep back).
Typography for data screens: titles 17–18, section titles 15 semibold, body 13–14. Nothing above 22 px except the app bar title.
Tests: golden-free widget tests for layout at 360 px and 1280 px (no overflow), dark mode, and PeriodButton ranges (month edges, custom range).
