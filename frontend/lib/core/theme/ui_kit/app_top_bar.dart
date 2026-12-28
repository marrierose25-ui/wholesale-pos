import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'phone_kit.dart';
import 'round_icon_button.dart';

/// True when this page was opened over another one, so it needs a way back.
/// `Navigator.canPop()` asks about the page on top instead: a menu page that
/// refreshed behind an open page then kept a back arrow and lost its menu.
bool openedOverAPage(BuildContext context) =>
    !(ModalRoute.of(context)?.isFirst ?? true);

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

  /// Small line under the title, on a phone.
  final String? subtitle;

  const AppTopBar({
    super.key,
    required this.title,
    this.showBack = true,
    this.chips = const [],
    this.actions = const [],
    this.onBack,
    this.backTooltip = 'Back',
    this.subtitle,
  });

  @override
  Size get preferredSize => const Size.fromHeight(64);

  /// A main page's name shrinks on a narrow phone; other titles (a customer's
  /// name) are cut.
  Widget _phoneTitle({required bool shrink, required double size}) {
    final text = Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: AppDesign.textStrong,
        fontSize: size,
        fontWeight: FontWeight.w700,
        fontFamily: AppDesign.fontBody,
        letterSpacing: -0.2,
      ),
    );
    return shrink ? FittedBox(fit: BoxFit.scaleDown, child: text) : text;
  }

  Widget _phone(BuildContext context) {
    final back = showBack
        ? onBack ?? () => Navigator.of(context).maybePop()
        : null;
    final menu = back == null ? PhoneMenu.of(context) : null;
    final openMenu = menu?.onOpen;
    final strong = AppDesign.textStrong;
    return Material(
      color: AppDesign.card,
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: 60,
          child: Padding(
            padding: EdgeInsets.only(left: back == null && openMenu == null ? 16 : 4, right: 10),
            child: Row(
              children: [
                if (back != null)
                  IconButton(
                    key: const ValueKey('app-top-bar-back'),
                    tooltip: backTooltip,
                    icon: Icon(
                      CupertinoIcons.chevron_left,
                      size: 22,
                      color: strong,
                    ),
                    onPressed: back,
                  )
                else if (openMenu != null)
                  IconButton(
                    key: const ValueKey('phone_menu'),
                    tooltip: 'Menu',
                    icon: Badge(
                      isLabelVisible: menu!.badge > 0,
                      backgroundColor: AppDesign.danger,
                      label: Text(
                        menu.badge > 99 ? '99+' : '${menu.badge}',
                        textScaler: TextScaler.noScaling,
                      ),
                      child: Icon(
                        CupertinoIcons.line_horizontal_3,
                        size: 25,
                        color: strong,
                      ),
                    ),
                    onPressed: openMenu,
                  ),
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        flex: 3,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Flexible(
                              child: _phoneTitle(
                                shrink: openMenu != null,
                                size: back != null
                                    ? 17
                                    : openMenu != null
                                    ? 20
                                    : 22,
                              ),
                            ),
                            if ((subtitle ?? '').isNotEmpty)
                              Flexible(
                                child: Text(
                                  subtitle!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppDesign.body(
                                    color: AppDesign.textSecondary,
                                    fontSize: 12.5,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (chips.isNotEmpty)
                        Flexible(
                          flex: 2,
                          child: Padding(
                            padding: const EdgeInsets.only(left: 8),
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  for (final chip in chips) ...[
                                    chip,
                                    const SizedBox(width: 6),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (actions.isNotEmpty)
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth:
                          MediaQuery.sizeOf(context).width *
                          (openMenu == null ? 0.6 : 0.68),
                    ),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      reverse: true,
                      child: Row(
                        children: [
                          for (final action in actions) ...[
                            const SizedBox(width: 6),
                            action,
                          ],
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (isPhone(context)) return _phone(context);
    final topPad = MediaQuery.paddingOf(context).top;
    return Container(
      padding: EdgeInsets.only(top: topPad),
      decoration: BoxDecoration(
        color: AppDesign.card,
        border: Border(bottom: BorderSide(color: AppDesign.hairline)),
      ),
      child: SizedBox(
        height: 64,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 20),
          child: LayoutBuilder(builder: (context, box) => Row(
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
                          fontSize: 19,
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
              if (actions.isNotEmpty)
                // Many buttons scroll, so the title keeps its room.
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: box.maxWidth * 0.8),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    reverse: true,
                    child: Row(
                      children: [
                        for (final action in actions) ...[
                          const SizedBox(width: 8),
                          action,
                        ],
                      ],
                    ),
                  ),
                ),
            ],
          )),
        ),
      ),
    );
  }
}
