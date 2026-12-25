import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../theme/app_design.dart';
import '../theme/ui_kit/ui_kit.dart';

/// One page of the app in the phone's bottom bar or on its More page.
class PhoneDestination {
  final String key;
  final IconData icon;
  final String label;
  final int badge;
  const PhoneDestination(this.key, this.icon, this.label, {this.badge = 0});
}

/// A page inside another one (Stores, Users…), one tap away on More.
class PhoneShortcut {
  final PhoneGroup group;
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  const PhoneShortcut(this.group, this.icon, this.label, this.onTap);
}

enum PhoneGroup {
  goods('Goods'),
  people('People and money'),
  shop('Shop');

  final String label;
  const PhoneGroup(this.label);
}

PhoneGroup _groupOf(String key) => switch (key) {
  'warehouse' || 'inventory' || 'purchased' || 'salesman' => PhoneGroup.goods,
  'settings' => PhoneGroup.shop,
  _ => PhoneGroup.people,
};

/// Phone shell: the page itself, a bottom bar of up to four pages and "More",
/// a grid with everything else. A page opened from More has a back arrow
/// instead of the bar.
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
  bool _more = false;

  /// Positions of the pages in the bar: the daily ones first, then whatever
  /// this account has. Five or fewer pages need no More.
  List<int> get _bar {
    final keys = [for (final d in widget.destinations) d.key];
    if (keys.length <= 5) return [for (var i = 0; i < keys.length; i++) i];
    const daily = ['dashboard', 'pos', 'bulk_orders', 'register'];
    final first = [
      for (final k in daily)
        if (keys.contains(k)) keys.indexOf(k),
    ];
    for (var i = 0; i < keys.length && first.length < 4; i++) {
      if (!first.contains(i)) first.add(i);
    }
    return first;
  }

  bool get _hasMore => widget.destinations.length > 5;
  bool get _inner => !_more && !_bar.contains(widget.selectedIndex);

  /// The phone's own back button. True when it was used up here.
  bool handleBack() {
    if (!_more && !_inner) return false;
    setState(() => _more = !_more);
    if (!_more) widget.onSelect(_bar.first);
    return true;
  }

  void _select(int index) {
    setState(() => _more = false);
    widget.onSelect(index);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<void>(
      canPop: !_more,
      onPopInvokedWithResult: (didPop, _) {
        // Every other tab is handled by the shell, which asks handleBack.
        if (!didPop && _more && widget.selectedIndex == 0) handleBack();
      },
      child: Scaffold(
        backgroundColor: AppDesign.screenBg,
        body: Stack(
          children: [
            // Kept alive under More, so a half-made sale is not lost.
            Offstage(
              offstage: _more,
              child: TickerMode(
                enabled: !_more,
                child: PhoneBack(
                  onBack: _inner ? () => setState(() => _more = true) : null,
                  child: widget.child,
                ),
              ),
            ),
            if (_more) _morePage(context),
          ],
        ),
        bottomNavigationBar: _inner ? null : _barWidget(),
      ),
    );
  }

  Widget _barWidget() {
    final bar = _bar;
    final hidden = [
      for (var i = 0; i < widget.destinations.length; i++)
        if (!bar.contains(i)) widget.destinations[i],
    ];
    return Container(
      decoration: BoxDecoration(
        color: AppDesign.card,
        border: Border(top: BorderSide(color: AppDesign.cardBorder)),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 60,
          child: Row(
            children: [
              for (final i in bar)
                _BarItem(
                  icon: widget.destinations[i].icon,
                  label: widget.destinations[i].label,
                  badge: widget.destinations[i].badge,
                  selected: !_more && widget.selectedIndex == i,
                  onTap: () => _select(i),
                ),
              if (_hasMore)
                _BarItem(
                  key: const ValueKey('phone_more'),
                  icon: CupertinoIcons.line_horizontal_3,
                  label: 'More',
                  badge: hidden.fold(0, (sum, d) => sum + d.badge),
                  selected: _more,
                  onTap: () => setState(() => _more = true),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _morePage(BuildContext context) {
    final bar = _bar;
    final name = widget.username.trim();
    return ColoredBox(
      color: AppDesign.screenBg,
      child: Column(
        children: [
          AppTopBar(
            title: 'More',
            showBack: false,
            actions: [
              CircleAvatar(
                radius: 18,
                backgroundColor: AppDesign.chipBlueFill,
                child: Text(
                  name.isEmpty ? '?' : name.characters.first.toUpperCase(),
                  style: TextStyle(
                    color: AppDesign.chipBlueText,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
              children: [
                for (final group in PhoneGroup.values)
                  ..._group(group, [
                    for (var i = 0; i < widget.destinations.length; i++)
                      if (!bar.contains(i) &&
                          _groupOf(widget.destinations[i].key) == group)
                        _MoreTile(
                          icon: widget.destinations[i].icon,
                          label: widget.destinations[i].label,
                          badge: widget.destinations[i].badge,
                          onTap: () => _select(i),
                        ),
                    for (final s in widget.shortcuts)
                      if (s.group == group)
                        _MoreTile(icon: s.icon, label: s.label, onTap: s.onTap),
                  ]),
              ],
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _group(PhoneGroup group, List<Widget> tiles) => [
    if (tiles.isNotEmpty) ...[
      Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 10),
        child: Text(
          group.label,
          style: TextStyle(
            color: AppDesign.textStrong,
            fontSize: 13,
            fontWeight: FontWeight.w700,
            fontFamily: AppDesign.fontBody,
          ),
        ),
      ),
      for (var i = 0; i < tiles.length; i += 3)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var j = i; j < i + 3; j++) ...[
                  if (j > i) const SizedBox(width: 10),
                  Expanded(
                    child: j < tiles.length ? tiles[j] : const SizedBox(),
                  ),
                ],
              ],
            ),
          ),
        ),
    ],
  ];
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
    super.key,
    required this.icon,
    required this.label,
    required this.badge,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final color = selected ? AppDesign.amountGreen : AppDesign.textSecondary;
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
                  Icon(icon, size: 22, color: color),
                  if (badge > 0)
                    Positioned(left: 12, top: -7, child: _CountDot(badge)),
                ],
              ),
              const SizedBox(height: 4),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  textScaler: TextScaler.noScaling,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: color,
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

class _MoreTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final int badge;
  final VoidCallback onTap;

  const _MoreTile({
    required this.icon,
    required this.label,
    this.badge = 0,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) => Material(
    color: AppDesign.card,
    clipBehavior: Clip.antiAlias,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
      side: BorderSide(color: AppDesign.cardBorder),
    ),
    child: InkWell(
      onTap: onTap,
      child: Stack(
        children: [
          Container(
            width: double.infinity,
            constraints: const BoxConstraints(minHeight: 88),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 14),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 24, color: AppDesign.primary),
                const SizedBox(height: 8),
                Text(
                  label,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: AppDesign.textStrong,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ],
            ),
          ),
          if (badge > 0) Positioned(right: 8, top: 8, child: _CountDot(badge)),
        ],
      ),
    ),
  );
}
