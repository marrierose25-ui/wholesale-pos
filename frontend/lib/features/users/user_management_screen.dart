import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend, kDefaultStaffPermissions;
import '../../core/auth/features.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

class UserManagementScreen extends StatefulWidget {
  final UserRepository userRepository;
  final User currentUser;

  const UserManagementScreen({
    super.key,
    required this.userRepository,
    required this.currentUser,
  });

  @override
  State<UserManagementScreen> createState() => _UserManagementScreenState();
}

class _UserManagementScreenState extends State<UserManagementScreen> {
  List<User> _users = [];
  bool _isLoading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadUsers();
  }

  Future<void> _loadUsers() async {
    setState(() {
      _isLoading = true;
      _error = null;
    });
    try {
      final users = await widget.userRepository.getAllUsers();
      if (!mounted) return;
      setState(() {
        _users = users;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _error = friendlyError(e);
      });
    }
  }

  void _showMessage(String message, {bool ok = true}) {
    showResult(context, ok: ok, title: message);
  }

  Future<void> _showAddUserDialog() async {
    final created = await showDialog<bool>(
      context: context,
      builder: (context) => _AddUserDialog(
        userRepository: widget.userRepository,
        // A shop has exactly one owner, so the owner option is offered only
        // while that seat is free instead of failing at save time.
        ownerSeatTaken: _users.any((u) => u.role == 'OWNER'),
      ),
    );
    if (created == true && mounted) {
      await _loadUsers();
      _showMessage('User created.');
    }
  }

  Future<void> _showEditPhoneDialog(User user) async {
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => _EditPhoneDialog(
        userRepository: widget.userRepository,
        user: user,
        actingUserId: widget.currentUser.id,
      ),
    );
    if (saved == true && mounted) {
      await _loadUsers();
      _showMessage('Phone number updated.');
    }
  }

  Future<void> _resetPassword(User user) async {
    final reset = await showDialog<bool>(
      context: context,
      builder: (context) => _ResetPasswordDialog(
        userRepository: widget.userRepository,
        targetUserId: user.id,
        actingUserId: widget.currentUser.id,
        username: user.username,
      ),
    );
    if (reset == true && mounted) {
      _showMessage('Password reset for ${user.username}.');
    }
  }

  Future<void> _toggleActive(User user) async {
    final activating = !user.isActive;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(activating ? 'Activate User?' : 'Deactivate User?'),
        content: Text(
          activating
              ? '${user.username} will be able to sign in again.'
              : '${user.username} will no longer be able to sign in. '
                    'Existing sales remain attributed to them.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: activating ? null : AppTheme.danger,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: Text(activating ? 'Activate' : 'Deactivate'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;

    try {
      await widget.userRepository.setUserActive(
        targetUserId: user.id,
        active: activating,
        actingUserId: widget.currentUser.id,
      );
      if (!mounted) return;
      await _loadUsers();
      _showMessage(activating ? 'User activated.' : 'User deactivated.');
    } catch (e) {
      if (mounted) {
        showResult(
          context,
          ok: false,
          title: 'Not saved',
          detail: friendlyError(e),
        );
      }
    }
  }

  Future<void> _deleteUser(User user) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Account?'),
        content: Text(
          '${user.username} will be removed from this list and can no longer '
          'sign in. Sales, shifts and cash movements they already recorded '
          'stay in your reports.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;

    try {
      await widget.userRepository.deleteUser(
        targetUserId: user.id,
        actingUserId: widget.currentUser.id,
      );
      if (!mounted) return;
      await _loadUsers();
      _showMessage('Account deleted.');
    } catch (e) {
      if (mounted) {
        showResult(
          context,
          ok: false,
          title: 'Not saved',
          detail: friendlyError(e),
        );
      }
    }
  }

  String? _selectedId;
  Set<String>? _draft;
  String? _draftFor;

  User? get _selected {
    for (final u in _users) {
      if (u.id == _selectedId) return u;
    }
    return _users.isEmpty ? null : _users.first;
  }

  Set<String> _draftOf(User u) {
    if (_draftFor != u.id || _draft == null) {
      _draftFor = u.id;
      _draft = {...u.permissions};
    }
    return _draft!;
  }

  Future<void> _savePermissions(User user) async {
    final draft = _draftOf(user);
    final ok = await runAction<bool>(
      context,
      action: () async {
        await widget.userRepository.setUserPermissions(
          user.id,
          draft.toList(),
        );
        return true;
      },
      successTitle: 'Permissions saved',
      successDetail: (_) => user.username,
      failTitle: 'Permissions not saved',
    );
    if (ok == true && mounted) {
      _draft = null;
      await _loadUsers();
    }
  }

  List<MoreMenuItem> _userMenu(User user) {
    final isSelf = user.id == widget.currentUser.id;
    return [
      MoreMenuItem(label: 'Reset password', onTap: () => _resetPassword(user)),
      if (!user.isDemo)
        MoreMenuItem(
          label: 'Change phone number',
          onTap: () => _showEditPhoneDialog(user),
        ),
      if (!isSelf && !user.isDemo)
        MoreMenuItem(
          label: user.isActive ? 'Deactivate' : 'Activate',
          onTap: () => _toggleActive(user),
        ),
      // Only a deactivated account can be deleted: the two steps keep a
      // mis-tap from removing an active login.
      if (!isSelf && !user.isDemo && !user.isActive)
        MoreMenuItem(
          label: 'Delete account',
          danger: true,
          onTap: () => _deleteUser(user),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final mainButton = TopBarPill(
      key: const ValueKey('users_add'),
      icon: CupertinoIcons.person_badge_plus,
      label: 'Add user',
      onTap: _showAddUserDialog,
    );
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Users',
        showBack: Navigator.of(context).canPop(),
        actions: [
          if (!isPhone(context)) mainButton,
          MoreMenu(
            items: [MoreMenuItem(label: 'Refresh', onTap: _loadUsers)],
          ),
        ],
      ),
      bottomNavigationBar: PhoneActionBar.of(context, [mainButton]),
      body: _isLoading
          ? const Center(child: CupertinoActivityIndicator())
          : _error != null
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_error!, style: TextStyle(color: AppDesign.danger)),
                  const SizedBox(height: 8),
                  TextButton(onPressed: _loadUsers, child: const Text('Retry')),
                ],
              ),
            )
          : LayoutBuilder(
              builder: (context, c) {
                final wide = c.maxWidth >= 900;
                final list = ListView(
                  padding: const EdgeInsets.fromLTRB(16, 18, 16, 28),
                  children: [
                    for (final u in _users)
                      _userCard(u, selected: wide && _selected?.id == u.id),
                  ],
                );
                if (!wide) return list;
                final sel = _selected;
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(width: 320, child: list),
                    VerticalDivider(width: 1, color: AppDesign.hairline),
                    Expanded(
                      child: sel == null
                          ? const SizedBox.shrink()
                          : _userDetail(sel),
                    ),
                  ],
                );
              },
            ),
    );
  }

  Widget _roleChip(User u) => StatusChip(
    u.role,
    tone: u.role == 'OWNER' ? StatusTone.purple : StatusTone.grey,
  );

  Widget _userCard(User u, {required bool selected}) {
    final isSelf = u.id == widget.currentUser.id;
    return Padding(
      padding: EdgeInsets.only(bottom: isPhone(context) ? 0 : 10),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: ValueKey('user_card_${u.id}'),
          borderRadius: BorderRadius.circular(AppDesign.cardRadius),
          onTap: () {
            if (MediaQuery.sizeOf(context).width >= 900) {
              setState(() => _selectedId = u.id);
            } else {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => Scaffold(
                    backgroundColor: AppDesign.screenBg,
                    appBar: AppTopBar(title: u.username),
                    body: StatefulBuilder(
                      builder: (context, _) => _userDetail(u, showHeader: false),
                    ),
                  ),
                ),
              );
            }
          },
          child: CardBox(
            padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
            decoration: BoxDecoration(
              color: AppDesign.card,
              borderRadius: BorderRadius.circular(AppDesign.cardRadius),
              border: Border.all(
                color: selected ? AppDesign.accent : AppDesign.cardBorder,
                width: selected ? 1.5 : 1,
              ),
              boxShadow: AppDesign.softCardShadow,
            ),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: (u.role == 'OWNER'
                            ? const Color(0xFF7C3AED)
                            : AppDesign.accent)
                        .withValues(alpha: 0.12),
                    shape: BoxShape.circle,
                  ),
                  child: Text(
                    u.username.isEmpty ? '?' : u.username.characters.first.toUpperCase(),
                    style: TextStyle(
                      color: u.role == 'OWNER'
                          ? const Color(0xFF7C3AED)
                          : AppDesign.accent,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        isSelf ? '${u.username} (you)' : u.username,
                        style: TextStyle(
                          color: u.isActive
                              ? AppDesign.textStrong
                              : AppDesign.textMuted,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          _roleChip(u),
                          if (u.isDemo)
                            const StatusChip('Demo', tone: StatusTone.blue),
                          if (!u.isActive)
                            const StatusChip('Disabled', tone: StatusTone.red),
                        ],
                      ),
                    ],
                  ),
                ),
                MoreMenu(items: _userMenu(u)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _userDetail(User user, {bool showHeader = true}) {
    final owner = user.role == 'OWNER';
    final draft = owner ? <String>{} : _draftOf(user);
    final features = kGrantableFeatures;
    final onCount = owner
        ? features.length
        : features.where((f) => draft.contains(f.key)).length;
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 28),
      children: [
        if (showHeader)
          Row(
            children: [
              Expanded(
                child: Text(
                  user.username,
                  style: TextStyle(
                    color: AppDesign.textStrong,
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              _roleChip(user),
              const SizedBox(width: 4),
              MoreMenu(items: _userMenu(user)),
            ],
          ),
        if (showHeader) const SizedBox(height: 14),
        KitCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              KitCardTitle(
                'What ${user.username} can see',
                trailing: Text(
                  owner
                      ? 'Owner sees everything'
                      : '$onCount of ${features.length} on',
                  key: const ValueKey('users_on_count'),
                  style: TextStyle(color: AppDesign.textMuted, fontSize: 12),
                ),
              ),
              const SizedBox(height: 12),
              LayoutBuilder(
                builder: (context, c) {
                  final columns = c.maxWidth >= 640
                      ? 3
                      : c.maxWidth >= 400
                      ? 2
                      : 1;
                  const gap = 10.0;
                  final w = (c.maxWidth - gap * (columns - 1)) / columns;
                  return Wrap(
                    spacing: gap,
                    runSpacing: gap,
                    children: [
                      for (final f in features)
                        SizedBox(
                          width: w,
                          child: _FeatureToggle(
                            key: ValueKey('perm_${f.key}'),
                            feature: f,
                            value: owner || draft.contains(f.key),
                            enabled: !owner,
                            onChanged: (v) => setState(() {
                              if (v) {
                                draft.add(f.key);
                              } else {
                                draft.remove(f.key);
                              }
                            }),
                          ),
                        ),
                    ],
                  );
                },
              ),
              if (!owner) ...[
                const SizedBox(height: 16),
                Align(
                  alignment: Alignment.centerRight,
                  child: BusyButton(
                    key: const ValueKey('users_save_permissions'),
                    label: 'Save',
                    onPressed: () => _savePermissions(user),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// One feature tick in the permissions grid.
class _FeatureToggle extends StatelessWidget {
  final FeatureDef feature;
  final bool value;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  const _FeatureToggle({
    super.key,
    required this.feature,
    required this.value,
    required this.enabled,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: enabled ? 1 : 0.6,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
        decoration: BoxDecoration(
          color: value ? AppDesign.accent.withValues(alpha: 0.06) : AppDesign.card,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: value ? AppDesign.accent.withValues(alpha: 0.4) : AppDesign.cardBorder,
          ),
        ),
        child: Row(
          children: [
            Icon(feature.icon, size: 16, color: AppDesign.textMuted),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                feature.label,
                style: TextStyle(color: AppDesign.textStrong, fontSize: 13),
              ),
            ),
            Switch(
              value: value,
              onChanged: enabled ? onChanged : null,
            ),
          ],
        ),
      ),
    );
  }
}

class _AddUserDialog extends StatefulWidget {
  final UserRepository userRepository;
  final bool ownerSeatTaken;

  const _AddUserDialog({
    required this.userRepository,
    required this.ownerSeatTaken,
  });

  @override
  State<_AddUserDialog> createState() => _AddUserDialogState();
}

class _AddUserDialogState extends State<_AddUserDialog> {
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _confirmController = TextEditingController();
  // Owner access is an all-access override; everyone else is defined purely by
  // the ticked feature set. Default to today's cashier matrix so a new staff
  // account is immediately usable and the owner can narrow it from there.
  bool _ownerAccess = false;
  final Set<String> _selected = {...kDefaultStaffPermissions};
  bool _isSaving = false;
  String? _error;

  @override
  void dispose() {
    _usernameController.dispose();
    _passwordController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final username = _usernameController.text.trim();
    final password = _passwordController.text;
    final role = _ownerAccess ? 'OWNER' : 'CASHIER';
    if (PhoneNumber.normalize(username) == null) {
      setState(() => _error = PhoneNumber.invalidMessage);
      return;
    }
    final min = UserRepository.minPasswordLengthFor(role);
    if (password.length < min) {
      setState(() => _error = 'Password must be at least $min characters.');
      return;
    }
    if (password != _confirmController.text) {
      setState(() => _error = 'Passwords do not match.');
      return;
    }

    setState(() {
      _isSaving = true;
      _error = null;
    });
    try {
      await widget.userRepository.createUser(
        username,
        password,
        role,
        permissions: _ownerAccess ? const [] : _selected.toList(),
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = friendlyError(e));
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Add New User'),
      content: SizedBox(
        width: 360,
        height: 480,
        child: SingleChildScrollView(
          // Room for the first box's floating label.
          padding: const EdgeInsets.only(top: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _usernameController,
                autofocus: true,
                keyboardType: TextInputType.phone,
                decoration: const InputDecoration(
                  labelText: 'Phone Number',
                  hintText: 'e.g. ${PhoneNumber.example}',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _passwordController,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Password (min 8, or 12 for owner)',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _confirmController,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Confirm Password',
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: const TextStyle(color: AppTheme.danger, fontSize: 13),
                ),
              ],
              const SizedBox(height: 8),
              CheckboxListTile(
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
                value: _ownerAccess,
                title: const Text('Owner access (sees everything)'),
                subtitle: widget.ownerSeatTaken
                    ? const Text('This shop already has an owner account.')
                    : null,
                onChanged: widget.ownerSeatTaken
                    ? null
                    : (v) => setState(() => _ownerAccess = v ?? false),
              ),
              if (!_ownerAccess) ...[
                const SizedBox(height: 4),
                _FeaturePicker(
                  selected: _selected,
                  enabled: true,
                  onToggle: (key, value) => setState(() {
                    if (value) {
                      _selected.add(key);
                    } else {
                      _selected.remove(key);
                    }
                  }),
                ),
              ] else
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    'Owner accounts see every tab and bypass feature ticks.',
                    style: TextStyle(color: AppDesign.textLo, fontSize: 12),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _isSaving ? null : _submit,
          child: _isSaving
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Create User'),
        ),
      ],
    );
  }
}

/// A reusable tick list over [kGrantableFeatures]. When [enabled] is false the
/// whole grid is greyed and inert (used when "Owner access" overrides the
/// ticks). Money Tracking is an ordinary tick here — both backends check the
/// tick (or the OWNER role) themselves, so ticking it is what grants the tab.
class _FeaturePicker extends StatelessWidget {
  final Set<String> selected;
  final bool enabled;
  final void Function(String key, bool value) onToggle;

  const _FeaturePicker({
    required this.selected,
    required this.enabled,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !enabled,
      child: Opacity(
        opacity: enabled ? 1 : 0.4,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Visible features',
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: AppDesign.textHi,
              ),
            ),
            const SizedBox(height: 4),
            for (final f in kGrantableFeatures)
              CheckboxListTile(
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
                value: selected.contains(f.key),
                title: Row(
                  children: [
                    Icon(f.icon, size: 18, color: AppDesign.textLo),
                    const SizedBox(width: 8),
                    Expanded(child: Text(f.label)),
                  ],
                ),
                onChanged: enabled ? (v) => onToggle(f.key, v ?? false) : null,
              ),
          ],
        ),
      ),
    );
  }
}

class _ResetPasswordDialog extends StatefulWidget {
  final UserRepository userRepository;
  final String targetUserId;
  final String actingUserId;
  final String username;

  const _ResetPasswordDialog({
    required this.userRepository,
    required this.targetUserId,
    required this.actingUserId,
    required this.username,
  });

  @override
  State<_ResetPasswordDialog> createState() => _ResetPasswordDialogState();
}

class _ResetPasswordDialogState extends State<_ResetPasswordDialog> {
  final _passwordController = TextEditingController();
  final _confirmController = TextEditingController();
  bool _isSaving = false;
  String? _error;

  @override
  void dispose() {
    _passwordController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final password = _passwordController.text;
    // Length is validated by the repository against the target user's role
    // (owner vs cashier), so the exact requirement is enforced server-side.
    if (password != _confirmController.text) {
      setState(() => _error = 'Passwords do not match.');
      return;
    }

    setState(() {
      _isSaving = true;
      _error = null;
    });
    try {
      await widget.userRepository.resetPassword(
        targetUserId: widget.targetUserId,
        newPassword: password,
        actingUserId: widget.actingUserId,
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = friendlyError(e));
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: Text('Reset Password for ${widget.username}'),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _passwordController,
              autofocus: true,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'New Password'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _confirmController,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Confirm New Password',
              ),
              onSubmitted: (_) => _submit(),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: const TextStyle(color: AppTheme.danger, fontSize: 13),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _isSaving ? null : _submit,
          child: _isSaving
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Reset Password'),
        ),
      ],
    );
  }
}

/// Lets the owner move an account onto a phone-number login (or change an
/// existing one). The demo account is excluded: it always signs in as `demo`.
class _EditPhoneDialog extends StatefulWidget {
  final UserRepository userRepository;
  final User user;
  final String actingUserId;

  const _EditPhoneDialog({
    required this.userRepository,
    required this.user,
    required this.actingUserId,
  });

  @override
  State<_EditPhoneDialog> createState() => _EditPhoneDialogState();
}

class _EditPhoneDialogState extends State<_EditPhoneDialog> {
  late final TextEditingController _phoneController = TextEditingController(
    text: widget.user.username,
  );
  bool _isSaving = false;
  String? _error;

  @override
  void dispose() {
    _phoneController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final phone = PhoneNumber.normalize(_phoneController.text);
    if (phone == null) {
      setState(() => _error = PhoneNumber.invalidMessage);
      return;
    }
    if (phone == widget.user.username) {
      Navigator.of(context).pop(false);
      return;
    }

    setState(() {
      _isSaving = true;
      _error = null;
    });
    try {
      await widget.userRepository.setUserPhone(
        userId: widget.user.id,
        phone: phone,
        actingUserId: widget.actingUserId,
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = friendlyError(e));
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: const Text('Change Phone Number'),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _phoneController,
              autofocus: true,
              keyboardType: TextInputType.phone,
              decoration: const InputDecoration(
                labelText: 'Phone Number',
                hintText: 'e.g. ${PhoneNumber.example}',
              ),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 8),
            Text(
              'This is the number the account signs in with.',
              style: TextStyle(color: AppDesign.textLo, fontSize: 12),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: const TextStyle(color: AppTheme.danger, fontSize: 13),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _isSaving ? null : _submit,
          child: _isSaving
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Save'),
        ),
      ],
    );
  }
}
