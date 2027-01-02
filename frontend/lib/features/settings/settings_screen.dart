import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart' show CloudApiClient;
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../../core/backend/app_backend.dart';
import '../../core/backend/settings_extras.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/app_theme.dart';
import '../../core/utils/save_text_file.dart';
import '../audit/audit_log_screen.dart';
import '../users/user_management_screen.dart';
import 'add_from_backup.dart';
import 'banks_section.dart';
import 'devices_screen.dart';
import 'shop_details_section.dart';
import 'web_backup.dart';
import 'local_data_ops_provider.dart';

import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';

/// Which code this app was made from; build_release.ps1 writes it.
const _build = String.fromEnvironment('APP_BUILD') == ''
    ? ''
    : ' • Build ${String.fromEnvironment('APP_BUILD')}';

class SettingsScreen extends StatefulWidget {
  final User currentUser;
  final AppBackend backend;
  final bool isDarkMode;
  final VoidCallback onToggleTheme;
  final VoidCallback onLogout;

  const SettingsScreen({
    super.key,
    required this.currentUser,
    required this.backend,
    required this.isDarkMode,
    required this.onToggleTheme,
    required this.onLogout,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _isExporting = false;
  int _rowsRead = 0;
  bool _isAdding = false;
  bool _isChecking = false;
  String? _addProgress;
  bool _rememberLogin = true;
  SettingsExtras? _extras;

  bool get _isOwner => widget.currentUser.role == 'OWNER';
  bool get _supportsLocalDataOps => widget.backend.supportsLocalDataOps;

  @override
  void initState() {
    super.initState();
    _extras = widget.backend.settingsExtras(
      widget.currentUser,
      onLogout: widget.onLogout,
    );
    final boot = _extras?.boot;
    if (boot != null) {
      // ONE sqflite round-trip for both values — two initState queries
      // serialize on the ffi isolate and the second leaks a pending timer
      // during widget-test teardown.
      _loadBootstrap(boot);
    } else {
      _loadRememberPreference();
    }
  }

  Future<void> _loadBootstrap(Future<SettingsBoot> Function() boot) async {
    final result = await boot();
    if (!mounted) return;
    setState(() {
      // Persistent sign-in is ON by default; only an explicit '0' disables it.
      _rememberLogin = result.remember != '0';
    });
  }

  Future<void> _loadRememberPreference() async {
    final value = await widget.backend.getSetting(SessionStore.rememberKey);
    if (!mounted) return;
    // Persistent sign-in is ON by default; only an explicit '0' disables it.
    setState(() => _rememberLogin = value != '0');
  }

  Future<void> _toggleRemember(bool value) async {
    setState(() => _rememberLogin = value);
    await widget.backend.setSetting(
      SessionStore.rememberKey,
      value ? '1' : '0',
    );
    // Turning it off drops any persisted session so it cannot auto-resume.
    if (!value) await widget.backend.session.clear();
  }

  /// The browser downloads the file. It wants a press for that, and reading a
  /// big shop takes longer than a press counts.
  Future<void> _saveWebBackup() async {
    setState(() {
      _isExporting = true;
      _rowsRead = 0;
    });
    try {
      final parts = await WebBackup(widget.backend.cloudApi!).read(
        onProgress: (rows) {
          if (mounted) setState(() => _rowsRead = rows);
        },
      );
      if (!mounted) return;
      final save = await confirmAction(
        context,
        title: 'The backup is ready',
        message:
            'The file holds all sales and customers, so store it securely. '
            'To bring it back, use a phone or PC.',
        confirmLabel: 'Save',
      );
      if (!save) return;
      final time = DateTime.now()
          .toIso8601String()
          .split('.')
          .first
          .replaceAll(':', '-');
      await saveTextFile(parts, 'wholesale_pos_backup_$time.json');
    } catch (e) {
      if (!mounted) return;
      await showResult(
        context,
        ok: false,
        title: 'Backup not saved',
        detail: friendlyError(e),
      );
    } finally {
      if (mounted) setState(() => _isExporting = false);
    }
  }

  Future<void> _addFromFile() async {
    final file = await openFile(
      acceptedTypeGroups: [
        XTypeGroup(label: 'Backup', extensions: ['json', 'gz']),
      ],
    );
    if (file == null || !mounted) return;
    final go = await confirmAction(
      context,
      title: 'Add items and customers?',
      message:
          'The items, stores, stock and customers of this file are added to '
          'your shop and reach all devices. Nothing is replaced or deleted. '
          'What you have already is skipped. Do this on one device only.',
      confirmLabel: 'Add',
    );
    if (!go || !mounted) return;
    setState(() {
      _isAdding = true;
      _addProgress = null;
    });
    try {
      final added = await addFromBackup(
        widget.backend,
        await file.readAsBytes(),
        schemaVersion: kLocalSchemaVersion,
        userId: widget.currentUser.id,
        onProgress: _supportsLocalDataOps
            ? null
            : (what, done, all) {
                if (mounted) {
                  setState(() => _addProgress = '$what $done of $all');
                }
              },
      );
      if (!mounted) return;
      await showResult(
        context,
        ok: true,
        title: 'Added',
        detail: '${added.items} items · ${added.customers} customers',
      );
    } catch (e) {
      if (!mounted) return;
      final stopped = _addProgress == null
          ? '${friendlyError(e)} You can use the same file again: nothing is '
                'added twice.'
          : '${friendlyError(e)}\nStopped after: $_addProgress. Choose the '
                'same file again to go on.';
      await showResult(
        context,
        ok: false,
        title: 'Not everything was added',
        detail: stopped,
      );
    } finally {
      if (mounted) {
        setState(() {
          _isAdding = false;
          _addProgress = null;
        });
      }
    }
  }

  Future<void> _openDevicesScreen() async {
    if (_supportsLocalDataOps) {
      final localData = (widget.backend as LocalDataOpsProvider).localDataOps;
      await Navigator.push<void>(
        context,
        MaterialPageRoute(
          builder: (_) => DevicesScreen(
            activationCodeProvider: localData.activationCode,
            fingerprintProvider: localData.deviceFingerprint,
            // 'license_code' == DeviceActivation.licenseCodeKey; the constant
            // lives in the native engine package, which the shared/web graph
            // must not import, so the key is spelled out here.
            licenseProvider: () => localData.getSetting('license_code'),
            api: CloudApiClient(),
          ),
        ),
      );
      return;
    }
    final api = widget.backend.cloudApi;
    if (api == null) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => DevicesScreen.signedIn(api: api),
      ),
    );
  }

  Future<void> _changePassword() async {
    final changed = await showDialog<bool>(
      context: context,
      builder: (context) => _ChangePasswordDialog(
        userRepository: widget.backend.users,
        userId: widget.currentUser.id,
        role: widget.currentUser.role,
      ),
    );
    if (changed == true && mounted) {
      await showResult(
        context,
        ok: true,
        title: 'Password changed',
        detail: 'Password changed successfully.',
      );
    }
  }

  /// A loss of money or goods that no page shows by itself.
  Future<void> _checkNumbers() async {
    setState(() => _isChecking = true);
    try {
      final wrong = await widget.backend.reporting!.wrongNumbers(
        userId: widget.currentUser.id,
      );
      if (!mounted) return;
      await showResult(
        context,
        ok: wrong.isEmpty,
        title: wrong.isEmpty ? 'All numbers add up' : 'Some numbers are wrong',
        detail: wrong.isEmpty
            ? 'Sales, payments, warehouse lists and stock were checked.'
            : 'Send a picture of this to the person who made the app. '
                  'Nothing was changed.\n\n'
                  '${wrong.take(10).join('\n')}'
                  '${wrong.length > 10 ? '\nand ${wrong.length - 10} more' : ''}',
      );
    } catch (e) {
      if (!mounted) return;
      await showResult(
        context,
        ok: false,
        title: 'Not checked',
        detail: friendlyError(e),
      );
    } finally {
      if (mounted) setState(() => _isChecking = false);
    }
  }

  Widget _checkTile() {
    return ListTile(
      key: const Key('settings_check_numbers'),
      leading: Icon(CupertinoIcons.checkmark_shield, color: AppDesign.accent),
      title: const Text('Check the numbers'),
      subtitle: const Text('Looks for anything that does not add up.'),
      trailing: _isChecking
          ? const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(CupertinoIcons.chevron_right),
      onTap: _isChecking ? null : _checkNumbers,
    );
  }

  Widget _addTile() {
    return ListTile(
      key: const Key('settings_add_from_file'),
      leading: Icon(
        CupertinoIcons.plus_square_on_square,
        color: AppDesign.accent,
      ),
      title: const Text('Add items and customers'),
      subtitle: Text(
        _isAdding && _addProgress != null
            ? _addProgress!
            : 'From a backup file, for all devices. Nothing is replaced.',
      ),
      trailing: _isAdding
          ? const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(CupertinoIcons.chevron_right),
      onTap: _isAdding ? null : () => once(this, _addFromFile),
    );
  }

  Widget _sectionCard(String title, Widget child, {Key? key}) {
    return KitCard(
      key: key,
      padding: const EdgeInsets.fromLTRB(4, 14, 4, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: KitCardTitle(title),
          ),
          const SizedBox(height: 6),
          Material(type: MaterialType.transparency, child: child),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final account = _sectionCard(
      'Account',
      Column(
        children: [
          ListTile(
            leading: Container(
              width: 36,
              height: 36,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: AppDesign.accent.withValues(alpha: 0.12),
                shape: BoxShape.circle,
              ),
              child: Text(
                widget.currentUser.username.isEmpty
                    ? '?'
                    : widget.currentUser.username.characters.first.toUpperCase(),
                style: TextStyle(
                  color: AppDesign.accent,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            title: Text(
              widget.currentUser.username,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            trailing: StatusChip(
              widget.currentUser.role,
              tone: _isOwner ? StatusTone.purple : StatusTone.grey,
            ),
          ),
          const Divider(height: 1, indent: 56),
          ListTile(
            leading: const Icon(CupertinoIcons.lock_rotation_open),
            title: const Text('Change Password'),
            trailing: const Icon(CupertinoIcons.chevron_right),
            onTap: _changePassword,
          ),
          if (_isOwner) ...[
            const Divider(height: 1, indent: 56),
            ListTile(
              leading: const Icon(CupertinoIcons.desktopcomputer),
              title: const Text('My devices'),
              trailing: const Icon(CupertinoIcons.chevron_right),
              onTap: _openDevicesScreen,
            ),
          ],
          const Divider(height: 1, indent: 56),
          SwitchListTile(
            secondary: const Icon(CupertinoIcons.square_arrow_right),
            title: Text(_supportsLocalDataOps ? 'Stay signed in on this PC' : 'Stay signed in in this browser'),
            value: _rememberLogin,
            onChanged: _toggleRemember,
          ),
          const Divider(height: 1, indent: 56),
          ListTile(
            leading: const Icon(
              CupertinoIcons.arrow_right_to_line,
              color: AppTheme.danger,
            ),
            title: const Text(
              'Logout',
              style: TextStyle(color: AppTheme.danger),
            ),
            onTap: widget.onLogout,
          ),
        ],
      ),
      key: const ValueKey('settings_account'),
    );
    final appearance = _sectionCard(
      'Appearance',
      SwitchListTile(
        secondary: Icon(
          widget.isDarkMode ? CupertinoIcons.moon : CupertinoIcons.sun_max,
        ),
        title: const Text('Dark Mode'),
        value: widget.isDarkMode,
        onChanged: (value) => widget.onToggleTheme(),
      ),
      key: const ValueKey('settings_appearance'),
    );
    final canUsers = widget.currentUser.can('users');
    final canAudit = widget.currentUser.can('audit');
    final people = _sectionCard(
      'People and records',
      Column(
        children: [
          if (canUsers)
            ListTile(
              key: const ValueKey('settings_users'),
              leading: const Icon(CupertinoIcons.person_2),
              title: const Text('Users'),
              trailing: const Icon(CupertinoIcons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => UserManagementScreen(
                    userRepository: widget.backend.users,
                    currentUser: widget.currentUser,
                  ),
                ),
              ),
            ),
          if (canUsers && canAudit) const Divider(height: 1, indent: 56),
          if (canAudit)
            ListTile(
              key: const ValueKey('settings_audit'),
              leading: const Icon(CupertinoIcons.doc_text),
              title: const Text('Audit log'),
              trailing: const Icon(CupertinoIcons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => AuditLogScreen(
                    saleRepository: widget.backend.sales,
                    currentUser: widget.currentUser,
                  ),
                ),
              ),
            ),
        ],
      ),
      key: const ValueKey('settings_people'),
    );
    final sections = <Widget>[
      if (widget.currentUser.mayDo('shop_details') &&
          widget.backend.shopProfile != null)
        _sectionCard(
          'Shop details',
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
            child: ShopDetailsSection(
              backend: widget.backend,
              userId: widget.currentUser.id,
            ),
          ),
          key: const ValueKey('settings_shop'),
        ),
      if (widget.currentUser.mayDo('banks') &&
          widget.backend.shopProfile != null)
        _sectionCard(
          'Banks',
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
            child: BanksSection(
              backend: widget.backend,
              userId: widget.currentUser.id,
            ),
          ),
          key: const ValueKey('settings_banks'),
        ),
      account,
      if (canUsers || canAudit) people,
      if (_extras?.sync != null)
        _sectionCard(
          'Cloud sync',
          _extras!.sync!,
          key: const ValueKey('settings_sync'),
        ),
      if (_isOwner)
        _sectionCard(
          'Waiting for you and data',
          Column(
            children: [
              if (widget.backend.reporting != null) ...[
                _checkTile(),
                const Divider(height: 1, indent: 56),
              ],
              if (_extras != null) ...[
                if (_extras!.dataTop != null) ...[
                  _extras!.dataTop!,
                  const Divider(height: 1, indent: 56),
                ],
                _addTile(),
                const Divider(height: 1, indent: 56),
                if (_extras!.dataBottom != null) _extras!.dataBottom!,
              ] else ...[
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  child: Text(
                    'The daily Google Drive backup runs on a phone or PC.',
                  ),
                ),
                const Divider(height: 1, indent: 56),
                ListTile(
                  leading: Icon(
                    CupertinoIcons.square_arrow_down,
                    color: AppDesign.accent,
                  ),
                  title: const Text('Export Data (Backup)'),
                  subtitle: Text(
                    _isExporting
                        ? 'Reading… $_rowsRead rows'
                        : 'Owner only. The file holds all sales and customers, '
                              'so store it securely.',
                  ),
                  trailing: _isExporting
                      ? const SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(CupertinoIcons.chevron_right),
                  onTap: _isExporting ? null : _saveWebBackup,
                ),
                const Divider(height: 1, indent: 56),
                _addTile(),
                const Divider(height: 1, indent: 56),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  child: Text('To bring back a backup, use a phone or PC.'),
                ),
              ],
            ],
          ),
          key: const ValueKey('settings_data'),
        ),
      // Saving a backup alone; restore and the rest stay the owner's.
      if (!_isOwner && widget.currentUser.mayDo('backup'))
        _sectionCard(
          'Data',
          _extras?.dataTop ??
              ListTile(
                leading: const Icon(CupertinoIcons.square_arrow_down),
                title: const Text('Export Data (Backup)'),
                onTap: _isExporting ? null : _saveWebBackup,
              ),
          key: const ValueKey('settings_data'),
        ),
      appearance,
    ];
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: const AppTopBar(title: 'Settings', showBack: false),
      body: LayoutBuilder(
        builder: (context, c) {
          final pad = c.maxWidth < 600 ? 12.0 : 24.0;
          final footer = _supportsLocalDataOps
              ? Padding(
                  padding: const EdgeInsets.only(top: 18),
                  child: Center(
                    child: Text(
                      'Wholesale POS • Database schema v${(widget.backend as LocalDataOpsProvider).localDataOps.schemaVersion}$_build',
                      style: TextStyle(color: AppTheme.muted, fontSize: 12),
                    ),
                  ),
                )
              : Padding(
                  padding: const EdgeInsets.only(top: 18),
                  child: Center(
                    child: Text(
                      'Wholesale POS • Cloud (browser)$_build',
                      style: TextStyle(color: AppTheme.muted, fontSize: 12),
                    ),
                  ),
                );
          if (c.maxWidth < 900) {
            return ListView(
              padding: EdgeInsets.fromLTRB(pad, 16, pad, 28),
              children: [
                for (var i = 0; i < sections.length; i++) ...[
                  if (i > 0) const SizedBox(height: 14),
                  sections[i],
                ],
                footer,
              ],
            );
          }
          final left = <Widget>[];
          final right = <Widget>[];
          for (var i = 0; i < sections.length; i++) {
            (i.isEven ? left : right).add(sections[i]);
          }
          List<Widget> spaced(List<Widget> xs) => [
            for (var i = 0; i < xs.length; i++) ...[
              if (i > 0) const SizedBox(height: 14),
              xs[i],
            ],
          ];
          return SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(pad, 16, pad, 28),
            child: Column(
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: Column(children: spaced(left))),
                    const SizedBox(width: 16),
                    Expanded(child: Column(children: spaced(right))),
                  ],
                ),
                footer,
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Change password dialog for native platform.
class _ChangePasswordDialog extends StatefulWidget {
  final UserRepository userRepository;
  final String userId;
  final String role;

  const _ChangePasswordDialog({
    required this.userRepository,
    required this.userId,
    required this.role,
  });

  @override
  State<_ChangePasswordDialog> createState() => _ChangePasswordDialogState();
}

class _ChangePasswordDialogState extends State<_ChangePasswordDialog> {
  final TextEditingController _currentController = TextEditingController();
  final TextEditingController _newController = TextEditingController();
  final TextEditingController _confirmController = TextEditingController();
  bool _isSaving = false;
  String? _error;

  @override
  void dispose() {
    _currentController.dispose();
    _newController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final current = _currentController.text;
    final next = _newController.text;
    final min = UserRepository.minPasswordLengthFor(widget.role);
    if (next.length < min) {
      setState(() => _error = 'New password must be at least $min characters.');
      return;
    }
    if (next != _confirmController.text) {
      setState(() => _error = 'New passwords do not match.');
      return;
    }

    setState(() {
      _isSaving = true;
      _error = null;
    });
    try {
      await widget.userRepository.changePassword(
        userId: widget.userId,
        currentPassword: current,
        newPassword: next,
      );
      if (!mounted) return;
      closeOnce(context, true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = friendlyError(e));
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final keyboard = media.viewInsets.bottom;
    final maxBodyHeight = (media.size.height - keyboard - 200).clamp(
      120.0,
      420.0,
    );
    return AlertDialog(
      title: const Text('Change Password'),
      content: MediaQuery(
        data: media.copyWith(viewInsets: EdgeInsets.zero),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 360, maxHeight: maxBodyHeight),
          child: SingleChildScrollView(
            clipBehavior: Clip.none,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: _currentController,
                  obscureText: true,
                  autofocus: true,
                  decoration: const InputDecoration(
                    labelText: 'Current Password',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _newController,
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
                    style: const TextStyle(
                      color: AppTheme.danger,
                      fontSize: 13,
                    ),
                  ),
                ],
              ],
            ),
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
              : const Text('Save'),
        ),
      ],
    );
  }
}

