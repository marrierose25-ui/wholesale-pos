# ROUND3-A progress

- [x] A1 tokens in `frontend/lib/core/theme/app_design.dart` (light + dark palettes, card/field/pill metrics, chip pairs, money tones)
- [x] A2 `frontend/lib/core/theme/ui_kit/` (barrel + 9 widgets), PeriodButton restyle, AmountText tone/strike, KpiTile restyle, PillTabBar alias
- [x] A3 `frontend/lib/core/feedback/` (result overlay, friendlyError map, runAction), raw error strings replaced across frontend/lib
- [x] A4 `frontend/lib/core/history/` (model/source, card, screen, preview scaffold + items table)
- [x] A5 all feature screens on AppTopBar; PillTabBar/ChoiceChip replaced with AppPillBar; overflow actions moved into MoreMenu (warehouse, item detail, inventory conflicts, reports refresh, stores add)
- [x] tests: 6 new core test files + screen matrix no-Exception check; existing affected test expectations updated for the restyle
- [x] docs: feature-ownership.md UI kit + history engine + feedback section
- [x] final verification: analyze clean after 3 attempts (first SIGTERM, second found 1 unused import, third clean); full test 1 run with 4 failures, failing files rerun until green (purchased 1 rerun, warehouse 2 reruns); web build 1 run pass; graphify 1 run pass; (c)–(e), (g), (h) not applicable
