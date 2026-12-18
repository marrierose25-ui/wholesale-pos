import 'package:cupertino_ui/cupertino_ui.dart';

import '../app_design.dart';
import 'round_icon_button.dart';

/// Shared inner-screen top bar: round back button, title, optional status
/// chips, then right-side actions. 64 px tall on desktop, 60 px on phone,
/// white with a bottom hairline. Implements [PreferredSizeWidget] so it can
/// be passed straight to `Scaffold.appBar`.
class AppTopBar extends StatelessWidget implements PreferredSizeWidget {
  final String title;
  final bool showBack;
  final List<Widget> chips;
  final List<Widget> actions;
  final VoidCallback? onBack;
  final String backTooltip;

  const AppTopBar({
    super.key,
    required this.title,
    this.showBack = true,
    this.chips = const [],
    this.actions = const [],
    this.onBack,
    this.backTooltip = 'Back',
  });

  @override
  Size get preferredSize => const Size.fromHeight(64);

  @override
  Widget build(BuildContext context) {
    final phone = MediaQuery.sizeOf(context).width < 600;
    final height = phone ? 60.0 : 64.0;
    final topPad = MediaQuery.paddingOf(context).top;
    return Container(
      padding: EdgeInsets.only(top: topPad),
      decoration: BoxDecoration(
        color: AppDesign.card,
        border: Border(bottom: BorderSide(color: AppDesign.hairline)),
      ),
      child: SizedBox(
        height: height,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: phone ? 12 : 20),
          child: Row(
            children: [
              if (showBack) ...[
                RoundIconButton(
                  key: const ValueKey('app-top-bar-back'),
                  icon: CupertinoIcons.chevron_left,
                  tooltip: backTooltip,
                  onTap: onBack ?? () => Navigator.of(context).maybePop(),
                ),
                const SizedBox(width: 12),
              ],
              Expanded(
                flex: 2,
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        maxLines: 2,
                        softWrap: true,
                        style: TextStyle(
                          color: AppDesign.textStrong,
                          fontSize: phone ? 17 : 19,
                          fontWeight: FontWeight.w700,
                          fontFamily: AppDesign.fontBody,
                          letterSpacing: -0.2,
                          height: 1.15,
                        ),
                      ),
                    ),
                    if (chips.isNotEmpty)
                      Flexible(
                        child: Padding(
                          padding: const EdgeInsets.only(left: 8),
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                for (var i = 0; i < chips.length; i++) ...[
                                  if (i > 0) const SizedBox(width: 6),
                                  chips[i],
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (phone && actions.isNotEmpty)
                Flexible(
                  flex: 3,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    reverse: true,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final action in actions) ...[
                          const SizedBox(width: 8),
                          action,
                        ],
                      ],
                    ),
                  ),
                )
              else
                for (final action in actions) ...[
                  const SizedBox(width: 8),
                  action,
                ],
            ],
          ),
        ),
      ),
    );
  }
}
