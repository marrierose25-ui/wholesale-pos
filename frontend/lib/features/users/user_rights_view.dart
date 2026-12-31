import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';

const _leftPages = [
  'pos',
  'customers',
  'history',
  'register',
  'bulk_orders',
  'salesman',
  'cost_profit',
  'reports',
  'dashboard',
  'register_history',
  'audit',
  'users',
];
const _rightPagesColumn = [
  'warehouse',
  'pickups',
  'inventory',
  'purchased',
  'settings',
];

/// What one person can do: a card for each page. Nothing changes until Save.
class UserRightsView extends StatefulWidget {
  final User user;
  final bool canEdit;
  final Future<void> Function(List<String> permissions) onSave;

  /// Above the cards, e.g. the name and the menu.
  final Widget? header;

  const UserRightsView({
    super.key,
    required this.user,
    required this.canEdit,
    required this.onSave,
    this.header,
  });

  @override
  State<UserRightsView> createState() => _UserRightsViewState();
}

class _UserRightsViewState extends State<UserRightsView> {
  /// What was pressed and differs from what is saved.
  final _switches = <String, bool>{};
  final _lines = <String, Right>{};
  final _open = <String>{};

  User get _saved => widget.user;

  List<String> get _draft {
    final out = {..._saved.permissions};
    void set(String key, String value) {
      out.removeWhere((p) => p.startsWith('$key:'));
      out.add('$key:$value');
    }

    _switches.forEach((page, on) {
      if (page == 'customers') {
        set('customers', on ? 'yes' : 'no');
      } else if (on) {
        out.addAll(kRightPages[page]!);
      } else {
        out.removeAll(kRightPages[page]!);
      }
    });
    _lines.forEach((key, right) {
      if (!kWarehouseTicks.contains(key)) {
        set(key, right.name);
      } else if (right == Right.yes) {
        out.add(key);
      } else {
        out.remove(key);
      }
    });
    return [...out, if (!out.contains(kRightsMarker)) kRightsMarker];
  }

  User _with(List<String> permissions) => User(
    id: _saved.id,
    username: _saved.username,
    passwordHash: '',
    salt: '',
    role: _saved.role,
    permissions: permissions,
  );

  int get _changes => _switches.length + _lines.length;

  void _press(String page, bool on) => setState(() {
    if (on == rightPageOn(_saved, page)) {
      _switches.remove(page);
    } else {
      _switches[page] = on;
    }
    if (!on) _open.remove(page);
  });

  void _choose(String key, Right right) => setState(() {
    if (right == may(_saved, key)) {
      _lines.remove(key);
    } else {
      _lines[key] = right;
    }
  });

  Widget _dot(String key) => Padding(
    padding: const EdgeInsets.only(left: 6),
    child: Container(
      key: ValueKey('dot_$key'),
      width: 8,
      height: 8,
      decoration: BoxDecoration(color: AppDesign.accent, shape: BoxShape.circle),
    ),
  );

  Widget _text(String text, {double size = 12, Color? color, bool bold = false}) =>
      Text(
        text,
        style: TextStyle(
          color: color ?? AppDesign.textMuted,
          fontSize: size,
          fontWeight: bold ? FontWeight.w700 : null,
        ),
      );

  Widget _line(User edited, RightRule rule) {
    final choices = [
      Right.yes,
      if (rule.canAsk) Right.ask,
      Right.no,
    ];
    final current = may(edited, rule.key);
    return Padding(
      key: ValueKey('line_${rule.key}'),
      padding: const EdgeInsets.only(top: 12),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 10,
        runSpacing: 6,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: _text(rule.label, size: 13, color: AppDesign.textStrong),
                  ),
                  if (_lines.containsKey(rule.key)) _dot(rule.key),
                ],
              ),
              if (rule.key == 'customer_save' &&
                  current == Right.no &&
                  rightPageOn(edited, 'pos'))
                _text('Can still add a new customer while selling.'),
            ],
          ),
          SizedBox(
            width: rule.canAsk ? 190 : 140,
            child: IgnorePointer(
              ignoring: !widget.canEdit,
              child: AppSegmented(
                tabs: [
                  for (final c in choices)
                    switch (c) {
                      Right.yes => 'Yes',
                      Right.ask => 'Ask',
                      Right.no => 'No',
                    },
                ],
                selectedIndex: choices.indexOf(current),
                onSelect: (i) => _choose(rule.key, choices[i]),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _card(User edited, String page) {
    final rules = [
      for (final r in kRightRules)
        if (r.page == page && r.key != 'customers') r,
    ];
    final on = rightPageOn(edited, page);
    final name = _saved.username;
    final left = [
      for (final r in rules)
        if (may(edited, r.key) != Right.no) r.label,
    ];
    final String summary;
    if (!on && page == 'customers' && rightPageOn(edited, 'pos')) {
      summary =
          'Hidden from $name. Can still choose and add a customer while '
          'selling.';
    } else if (!on) {
      summary = left.isEmpty
          ? 'Hidden from $name'
          : 'Hidden, but can still: ${left.join(', ')}';
    } else if (page == 'users') {
      summary = 'Can look, not change';
    } else if (rules.isEmpty) {
      summary = 'Can see it';
    } else {
      int count(Right right) =>
          rules.where((r) => may(edited, r.key) == right).length;
      summary = [
        if (count(Right.yes) > 0) '${count(Right.yes)} yes',
        if (count(Right.ask) > 0) '${count(Right.ask)} ask first',
        if (count(Right.no) > 0) '${count(Right.no)} no',
      ].join(' · ');
    }
    final canOpen = on && rules.isNotEmpty;
    final open = canOpen && _open.contains(page);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: KitCard(
        key: ValueKey('page_$page'),
        padding: const EdgeInsets.fromLTRB(14, 10, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: InkWell(
                    key: ValueKey('open_$page'),
                    onTap: canOpen
                        ? () => setState(
                            () => open ? _open.remove(page) : _open.add(page),
                          )
                        : null,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: _text(
                                kRightPageLabels[page]!,
                                size: 14,
                                color: AppDesign.textStrong,
                                bold: true,
                              ),
                            ),
                            if (_switches.containsKey(page)) _dot(page),
                            if (canOpen)
                              Icon(
                                open ? Icons.expand_less : Icons.expand_more,
                                size: 18,
                                color: AppDesign.textMuted,
                              ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        _text(summary),
                      ],
                    ),
                  ),
                ),
                if (page != 'settings')
                  Switch(
                    key: ValueKey('switch_$page'),
                    value: on,
                    onChanged: widget.canEdit ? (v) => _press(page, v) : null,
                  ),
              ],
            ),
            if (open)
              for (final rule in rules) _line(edited, rule),
          ],
        ),
      ),
    );
  }

  Widget _ownerOnly() => KitCard(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _text(
          'Only the main owner',
          size: 14,
          color: AppDesign.textStrong,
          bold: true,
        ),
        const SizedBox(height: 4),
        _text(
          'Nobody else can get these. So no one can lock you out or give '
          'themselves more.',
        ),
        for (final line in const [
          'Add, stop and delete people',
          'Change what someone can do',
          'Passwords and phone numbers',
          'Phones and PCs signed in',
          'Bring back a backup',
        ])
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: _text(line, size: 13, color: AppDesign.textStrong),
          ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final edited = _with(_draft);
    return Column(
      children: [
        Expanded(
          child: LayoutBuilder(
            builder: (context, c) {
              final left = [for (final p in _leftPages) _card(edited, p)];
              final right = [
                for (final p in _rightPagesColumn) _card(edited, p),
                _ownerOnly(),
              ];
              return ListView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                children: [
                  if (widget.header != null) widget.header!,
                  _text(
                    'What ${_saved.username} can do',
                    size: 18,
                    color: AppDesign.textStrong,
                    bold: true,
                  ),
                  const SizedBox(height: 4),
                  _text(
                    'Switch a page on or off, then set each line. Nothing '
                    'changes until you save.',
                  ),
                  const SizedBox(height: 10),
                  KitCard(
                    child: _text(
                      'Yes does it alone. Ask sends a request, and nothing '
                      'changes until someone who may do it says yes. No hides '
                      'it.',
                      size: 13,
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (c.maxWidth >= 900)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(child: Column(children: left)),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: right,
                          ),
                        ),
                      ],
                    )
                  else ...[
                    ...left,
                    ...right,
                  ],
                ],
              );
            },
          ),
        ),
        if (_changes > 0)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: SafeArea(
              top: false,
              child: Row(
                children: [
                  Expanded(
                    child: _text(
                      '$_changes ${_changes == 1 ? 'change' : 'changes'}',
                      size: 13,
                    ),
                  ),
                  BusyButton(
                    key: const ValueKey('users_undo'),
                    label: 'Undo',
                    style: BusyButtonStyle.outline,
                    onPressed: () async => setState(() {
                      _switches.clear();
                      _lines.clear();
                    }),
                  ),
                  const SizedBox(width: 8),
                  BusyButton(
                    key: const ValueKey('users_save_permissions'),
                    label: 'Save',
                    onPressed: () => widget.onSave(_draft),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
