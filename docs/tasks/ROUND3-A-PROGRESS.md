# ROUND3-A progress

- [x] A1 tokens in `frontend/lib/core/theme/app_design.dart` (light + dark palettes, card/field/pill metrics, chip pairs, money tones)
- [x] A2 `frontend/lib/core/theme/ui_kit/` (barrel + 9 widgets), PeriodButton restyle, AmountText tone/strike, KpiTile restyle; unused PillTabBar alias removed in follow-up
- [x] A3 `frontend/lib/core/feedback/` (result overlay, friendlyError map, runAction), raw error strings replaced across frontend/lib
- [x] A4 `frontend/lib/core/history/` (model/source, card, screen, preview scaffold + items table)
- [x] A5 all feature screens on AppTopBar; PillTabBar/ChoiceChip replaced with AppPillBar; overflow actions moved into MoreMenu (warehouse, item detail, inventory conflicts, reports refresh, stores add)
- [x] tests: 6 new core test files + screen matrix no-Exception check; existing affected test expectations updated for the restyle
- [x] docs: feature-ownership.md UI kit + history engine + feedback section
- [x] accepted R3-A committed as `3579bd6`
- [x] F1 `friendlyError` passes plain sentences through, keeps dynamic details, and still falls back for technical text
- [x] F2 unused `pill_tab_bar.dart` and its `data_kit_test.dart` group removed; layout smoke now uses `AppPillBar`
- [x] F3 exact full-suite numbers (`N passed, S skipped, F failed`) recorded as a reporting rule
- [x] final verification after follow-ups: analyze 3 attempts (SIGTERM, 1 unnecessary import, clean); full test 1 run — 1549 passed, 1 skipped, 0 failed; focused affected test runs 2 green; web build 1 pass; graphify 1 pass; (c)–(e), (g), (h) not applicable
