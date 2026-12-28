import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../theme/app_design.dart';
import '../theme/ui_kit/ui_kit.dart';

/// One page of the app in the phone's bottom bar or its side menu.
class PhoneDestination {
  final String key;
  final IconData icon;
  final String label;
  final int badge;
  const PhoneDestination(this.key, this.icon, this.label, {this.badge = 0});
}

/// A page inside another one (Stores, Users…), one tap away in the menu.
class PhoneShortcut {
  final PhoneGroup group;
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  const PhoneShortcut(this.group, this.icon, this.label, this.onTap);
}

/// The order of the side menu.
enum PhoneGroup { goods, people, shop }

PhoneGroup _groupOf(String key) => switch (key) {
  'warehouse' || 'inventory' || 'purchased' || 'salesman' => PhoneGroup.goods,
  'settings' => PhoneGroup.shop,
  _ => PhoneGroup.people,
};

/// Phone shell: the page itself, a floating bar of up to five pages at the
/// bottom, and a side menu with everything else behind the menu button in the
/// page's header.
class PhoneFrame extends StatefulWidget {
  final List<PhoneDestination> destinations;
  final List<PhoneShortcut> shortcuts;
  final int selectedIndex;
  final ValueChanged<int> onSelect;
  final String username;
  final Widget child;

  const PhoneFrame({
    super.key,
    required this.destinations,
    required this.shortcuts,
    required this.selectedIndex,
    required this.onSelect,
    required this.username,
    required this.child,
  });

  @override
  State<PhoneFrame> createState() => PhoneFrameState();
}

class PhoneFrameState extends State<PhoneFrame> {
  final _scaffold = GlobalKey<ScaffoldState>();

  /// Positions of the pages in the bar: the daily ones first, then whatever
  /// this account has. Five or fewer pages all fit.
  List<int> get _bar {
    final keys = [for (final d in widget.destinations) d.key];
    if (keys.length <= 5) return [for (var i = 0; i < keys.length; i++) i];
    const daily = ['dashboard', 'pos', 'bulk_orders', 'register', 'salesman'];
    final first = [
      for (final k in daily)
        if (keys.contains(k)) keys.indexOf(k),
    ];
    for (var i = 0; i < keys.length && first.length < 5; i++) {
      if (!first.contains(i)) first.add(i);
    }
    return first;
  }

  /// The phone's own back button. True when it was used up here.
  bool handleBack() {
    if (!(_scaffold.currentState?.isDrawerOpen ?? false)) return false;
    _scaffold.currentState!.closeDrawer();
    return true;
  }

  void _fromMenu(VoidCallback open) {
    _scaffold.currentState?.closeDrawer();
    open();
  }

  @override
  Widget build(BuildContext context) {
    final bar = _bar;
    final rest = [
      for (var i = 0; i < widget.destinations.length; i++)
        if (!bar.contains(i)) i,
    ];
    final hasMenu = rest.isNotEmpty || widget.shortcuts.isNotEmpty;
    return Scaffold(
      key: _scaffold,
      backgroundColor: AppDesign.screenBg,
      drawer: hasMenu ? _menu(rest) : null,
      body: PhoneMenu(
        onOpen: hasMenu ? () => _scaffold.currentState?.openDrawer() : null,
        badge: rest.fold(0, (sum, i) => sum + widget.destinations[i].badge),
        child: widget.child,
      ),
      bottomNavigationBar: SafeArea(
        top: false,
        minimum: const EdgeInsets.only(bottom: 10),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
          child: Material(
            color: AppDesign.phoneBar,
            elevation: 6,
            shadowColor: Colors.black45,
            shape: const StadiumBorder(),
            clipBehavior: Clip.antiAlias,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: SizedBox(
                height: 66,
                child: Row(
                  children: [
                    for (final i in bar)
                      _BarItem(
                        icon: widget.destinations[i].icon,
                        label: widget.destinations[i].label,
                        badge: widget.destinations[i].badge,
                        selected: widget.selectedIndex == i,
                        onTap: () => widget.onSelect(i),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _menu(List<int> rest) {
    Widget page(int i) => _MenuRow(
      icon: widget.destinations[i].icon,
      label: widget.destinations[i].label,
      badge: widget.destinations[i].badge,
      selected: widget.selectedIndex == i,
      onTap: () => _fromMenu(() => widget.onSelect(i)),
    );
    final settings = [
      for (final i in rest)
        if (widget.destinations[i].key == 'settings') i,
    ];
    return Drawer(
      width: (MediaQuery.sizeOf(context).width * 0.75).clamp(0, 320),
      shape: const RoundedRectangleBorder(),
      backgroundColor: AppDesign.card,
      child: Column(
        children: [
          ColoredBox(
            color: AppDesign.chipGreenFill,
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 20, 12, 24),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Wholesale POS',
                            style: TextStyle(
                              color: AppDesign.textStrong,
                              fontSize: 19,
                              fontWeight: FontWeight.w700,
                              fontFamily: AppDesign.fontBody,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            widget.username.trim(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: AppDesign.textSecondary,
                              fontSize: 13,
                              fontFamily: AppDesign.fontBody,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Close menu',
                      style: IconButton.styleFrom(
                        backgroundColor: AppDesign.phoneBar.withValues(
                          alpha: 0.12,
                        ),
                      ),
                      icon: Icon(
                        CupertinoIcons.xmark,
                        size: 18,
                        color: AppDesign.textStrong,
                      ),
                      onPressed: () => _scaffold.currentState?.closeDrawer(),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(vertical: 8),
              children: [
                for (final group in PhoneGroup.values) ...[
                  for (final i in rest)
                    if (!settings.contains(i) &&
                        _groupOf(widget.destinations[i].key) == group)
                      page(i),
                  for (final s in widget.shortcuts)
                    if (s.group == group)
                      _MenuRow(
                        icon: s.icon,
                        label: s.label,
                        onTap: () => _fromMenu(s.onTap),
                      ),
                ],
                if (settings.isNotEmpty)
                  Divider(height: 17, color: AppDesign.hairline),
                for (final i in settings) page(i),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CountDot extends StatelessWidget {
  final int count;
  const _CountDot(this.count);

  @override
  Widget build(BuildContext context) => Container(
    constraints: const BoxConstraints(minWidth: 18),
    height: 18,
    padding: const EdgeInsets.symmetric(horizontal: 5),
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: AppDesign.danger,
      borderRadius: BorderRadius.circular(9),
    ),
    child: Text(
      count > 99 ? '99+' : '$count',
      textScaler: TextScaler.noScaling,
      style: const TextStyle(
        color: Colors.white,
        fontSize: 11,
        height: 1,
        fontWeight: FontWeight.w700,
      ),
    ),
  );
}

class _BarItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final int badge;
  final bool selected;
  final VoidCallback onTap;

  const _BarItem({
    required this.icon,
    required this.label,
    required this.badge,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    const white = Colors.white;
    return Expanded(
      child: Semantics(
        button: true,
        selected: selected,
        child: InkWell(
          onTap: onTap,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Stack(
                clipBehavior: Clip.none,
                children: [
                  Container(
                    width: 36,
                    height: selected ? 36 : 28,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: selected ? white : Colors.transparent,
                    ),
                    child: Icon(
                      icon,
                      size: 21,
                      color: selected ? AppDesign.phoneBar : white,
                    ),
                  ),
                  if (badge > 0)
                    Positioned(left: 22, top: -4, child: _CountDot(badge)),
                ],
              ),
              const SizedBox(height: 2),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  textScaler: TextScaler.noScaling,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: white,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MenuRow extends StatelessWidget {
  final IconData icon;
  final String label;
  final int badge;
  final bool selected;
  final VoidCallback onTap;

  const _MenuRow({
    required this.icon,
    required this.label,
    this.badge = 0,
    this.selected = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    selected: selected,
    child: Material(
      color: selected ? AppDesign.chipGreenFill : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
          child: Row(
            children: [
              Icon(icon, size: 23, color: AppDesign.primary),
              const SizedBox(width: 18),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    color: AppDesign.textStrong,
                    fontSize: 15.5,
                    fontWeight: FontWeight.w600,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
              if (badge > 0) _CountDot(badge),
            ],
          ),
        ),
      ),
    ),
  );
}
