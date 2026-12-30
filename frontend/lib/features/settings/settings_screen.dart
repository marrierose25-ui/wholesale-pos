import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart' show CloudApiClient;
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../../core/backend/app_backend.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/app_theme.dart';
import '../../core/utils/save_text_file.dart';
import '../audit/audit_log_screen.dart';
import '../users/user_management_screen.dart';
import 'add_from_backup.dart';
import 'banks_section.dart';
import 'devices_screen.dart';
import 'drive_backup_tile_web.dart' if (dart.library.io) 'drive_backup_tile.dart';
import 'shop_details_section.dart';
import 'web_backup.dart';
import 'local_data_ops_provider.dart';

import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';

class SettingsScreen extends StatefulWidget {
  final User currentUser;
  final AppBackend backend;
  final bool isDarkMode;
  final VoidCallback onToggleTheme;
  final VoidCallback onLogout;
  final dynamic syncRuntime;

  /// Null in a build without a Google client: the tile is not shown.
  final dynamic driveBackup;

  const SettingsScreen({
    super.key,
    required this.currentUser,
    required this.backend,
    required this.isDarkMode,
    required this.onToggleTheme,
    required this.onLogout,
    this.syncRuntime,
    this.driveBackup,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _isExporting = false;
  int _rowsRead = 0;
  bool _isImporting = false;
  bool _isAdding = false;
  bool _rememberLogin = true;
  bool _isSyncing = false;
  int _pendingOwnerActions = 0;
  bool _pendingStoreCorrupt = false;
  bool _isReconcilingOwnerActions = false;

  bool get _isOwner => widget.currentUser.role == 'OWNER';
  bool get _supportsLocalDataOps => widget.backend.supportsLocalDataOps;

  @override
  void initState() {
    super.initState();
    if (widget.backend.supportsLocalDataOps) {
      // ONE sqflite round-trip for both values — two initState queries
      // serialize on the ffi isolate and the second leaks a pending timer
      // during widget-test teardown.
      _loadBootstrap();
    } else {
      _loadRememberPreference();
    }
    // The NativeBackend path already loaded pending status inside
    // settingsBootstrap — a second initState query would leak an ffi timer.
  }

  Future<void> _loadBootstrap() async {
    final boot = await (widget.backend as dynamic).settingsBootstrap();
    if (!mounted) return;
    setState(() {
      // Persistent sign-in is ON by default; only an explicit '0' disables it.
      _rememberLogin = boot.remember != '0';
      _pendingOwnerActions = boot.pendingOwnerActions;
      _pendingStoreCorrupt = boot.pendingOwnerActionsCorrupt;
    });
  }

  /// Persistent owner recovery entry point. Loads the durable
  /// pending-transition count (and corruption state) so the owner can retry
  /// authorization any time — after restart, deferral, or a missing cloud
  /// target that has since synced.
  Future<void> _refreshPendingOwnerActions() async {
    if (!_isOwner ||
        !_supportsLocalDataOps) {
      return;
    }
    final backend = widget.backend as dynamic;
    try {
      final status = await backend.pendingOwnerActionStatus();
      if (!mounted) return;
      setState(() {
        _pendingOwnerActions = status.count;
        _pendingStoreCorrupt = status.corrupt;
      });
    } catch (_) {
      // The database can be closed while this refresh is in flight during
      // widget teardown — a missing count is harmless, never crash the UI.
    }
  }

  Future<void> _authorizePendingOwnerActions() async {
    if (_isReconcilingOwnerActions || !_supportsLocalDataOps) {
      return; // single-flight: no parallel flows
    }
    final backend = widget.backend as dynamic;
    final reconciler = await backend.ownerActionReconciler();
    if (!mounted) return;
    if (reconciler == null) {
      await showResult(
        context,
        ok: false,
        title: 'Not available',
        detail: 'This build cannot reach the cloud authorization service.',
      );
      return;
    }
    final usernameController = TextEditingController();
    final passwordController = TextEditingController();
    final go = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: const Text('Authorize pending voids'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Voids recorded while offline need owner authorization. '
              'Sign in with your cloud account to release them.',
            ),
            const SizedBox(height: 12),
            TextField(
              controller: usernameController,
              decoration: const InputDecoration(labelText: 'Username'),
            ),
            TextField(
              controller: passwordController,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Password'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Later'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Authorize'),
          ),
        ],
      ),
    );
    if (go != true || !mounted) return;
    setState(() => _isReconcilingOwnerActions = true);
    try {
      final result = await reconciler.reconcile(
        username: usernameController.text.trim(),
        password: passwordController.text,
      );
      passwordController.clear();
      usernameController.clear();
      if (!mounted) return;
      await showResult(
        context,
        ok: result.error == null,
        title: result.error == null
            ? 'Owner actions authorized'
            : 'Authorization not completed',
        detail:
            result.error ??
            '${result.confirmed} pending void'
                '${result.confirmed == 1 ? '' : 's'} authorized.'
                '${result.conflicts > 0 ? ' ${result.conflicts} conflict(s) need review.' : ''}',
      );
    } catch (e) {
      if (mounted) {
        await showResult(
          context,
          ok: false,
          title: 'Authorization failed',
          detail: friendlyError(e),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isReconcilingOwnerActions = false);
        _refreshPendingOwnerActions();
      }
    }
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

  Future<void> _exportData() async {
    if (!_supportsLocalDataOps) return _saveWebBackup();
    setState(() => _isExporting = true);
    try {
      final localData = (widget.backend as LocalDataOpsProvider).localDataOps;
      final path = await localData.exportBackup(userId: widget.currentUser.id);
      if (mounted) {
        await showResult(
          context,
          ok: true,
          title: 'Backup saved',
          detail: 'Backup saved to: $path',
        );
      }
    } catch (e) {
      if (mounted) {
        await showResult(
          context,
          ok: false,
          title: 'Backup not saved',
          detail: friendlyError(e),
        );
      }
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
    setState(() => _isAdding = true);
    try {
      final added = await addFromBackup(
        widget.backend,
        await file.readAsBytes(),
        schemaVersion: kLocalSchemaVersion,
        userId: widget.currentUser.id,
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
      await showResult(
        context,
        ok: false,
        title: 'Not everything was added',
        detail:
            '${friendlyError(e)} You can use the same file again: nothing is '
            'added twice.',
      );
    } finally {
      if (mounted) setState(() => _isAdding = false);
    }
  }

  Future<void> _importData() async {
    if (!_supportsLocalDataOps) return;
    // Use file_selector for picking files - available on mobile/desktop
    final typeGroup = XTypeGroup(label: 'Backup', extensions: ['json', 'gz']);
    final file = await openFile(acceptedTypeGroups: [typeGroup]);

    if (file == null) return;
    if (!mounted) return;

    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Restore Data?'),
        content: const Text(
          'WARNING: This will completely delete all current sales, products, '
          'and users (including passwords), replacing them with the backup '
          'data. This action cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Restore Data'),
          ),
        ],
      ),
    );

    if (confirm != true || !mounted) return;

    setState(() => _isImporting = true);
    try {
      final localData = (widget.backend as LocalDataOpsProvider).localDataOps;
      await localData.restoreBackup(file.path, userId: widget.currentUser.id);
      // UI-04: the running sync loop and the signed-in session belong to the
      // database that was just replaced. Stop syncing, forget the session and
      // block the app until it is reopened, so nothing stale is written back.
      if (!mounted) return;
      await lockAppAfterRestore(
        navigator: Navigator.of(context, rootNavigator: true),
        session: widget.backend.session,
        syncService: widget.syncRuntime?.service,
      );
    } catch (e) {
      if (mounted) {
        await showResult(
          context,
          ok: false,
          title: 'Restore not completed',
          detail: friendlyError(e),
        );
      }
    } finally {
      if (mounted) setState(() => _isImporting = false);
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

  /// One manual cycle, forced to download as well as upload. The regular timer
  /// pulls every couple of minutes, so this is the "I want it now" action.
  Future<void> _syncNow() async {
    final runtime = widget.syncRuntime;
    if (runtime == null || _isSyncing) return;
    setState(() => _isSyncing = true);
    try {
      final result = await runtime.service.syncNow(forcePull: true);
      if (!mounted) return;
      final status = runtime.service.status.value;
      await showResult(
        context,
        ok: result.ok,
        title: result.ok ? 'Sync complete' : 'Sync failed',
        detail: result.ok ? status.summary : result.error ?? 'Sync failed.',
      );
    } finally {
      if (mounted) setState(() => _isSyncing = false);
    }
  }

  /// Redeems the shop's activation code on this device. Without it a PC that
  /// only holds a legacy `license.key` cannot sync at all: the file carries no
  /// tenant, so the gateway refuses it. Data on this device is untouched.
  Future<void> _activateThisDevice() async {
    if (!_supportsLocalDataOps) return;
    final localData = (widget.backend as LocalDataOpsProvider).localDataOps;
    final code = await showDialog<String>(
      context: context,
      builder: (context) => const _ActivationCodeDialog(),
    );
    if (code == null || code.trim().isEmpty || !mounted) return;

    setState(() => _isSyncing = true);
    try {
      final result = await localData.redeemActivationCode(code);
      if (!mounted) return;
      if (!result.ok) {
        await showResult(
          context,
          ok: false,
          title: 'Activation failed',
          detail: result.error ?? 'Activation failed.',
        );
        return;
      }

      final runtime = widget.syncRuntime;
      final sync = runtime == null
          ? null
          : await runtime.service.syncNow(forcePull: true);
      if (!mounted) return;
      final applied = sync?.applied ?? 0;
      await showResult(
        context,
        ok: true,
        title: 'Device activated',
        detail: applied > 0
            ? 'This device is activated · $applied record(s) downloaded from your other devices.'
            : 'This device is activated for cloud sync.',
      );
    } finally {
      if (mounted) setState(() => _isSyncing = false);
    }
  }

  /// Operator surface for quarantined sync records: the cloud
  /// permanently refused these rows, so they are kept — payload, identity,
  /// error and timestamps intact — until the operator retries or discards
  /// each one deliberately. Nothing here ever deletes automatically.
  Future<void> _reviewQuarantined() async {
    final service = widget.syncRuntime?.service;
    if (service == null) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => _QuarantineReviewDialog(
        service: service,
        userId: widget.currentUser.id,
        isOwner: _isOwner,
      ),
    );
  }

  Widget _syncCard(dynamic status) {
    final failing = status.isFailing;
    final IconData icon;
    if (!status.configured) {
      icon = CupertinoIcons.wifi_exclamationmark;
    } else if (failing) {
      icon = CupertinoIcons.wifi_exclamationmark;
    } else if (status.isConnected) {
      icon = CupertinoIcons.checkmark_circle;
    } else {
      icon = CupertinoIcons.arrow_2_circlepath;
    }

    final queued = status.queued;
    final quarantined = status.quarantined;
    final deferredLine = status.deferredLine;
    final subtitle = [
      status.summary,
      if (queued > 0)
        '$queued change${queued == 1 ? '' : 's'} waiting to upload.',
      ?deferredLine,
    ].join('\n');

    return GlassCard(
      padding: EdgeInsets.zero,
      child: Column(
        children: [
          ListTile(
            leading: Icon(
              icon,
              color: failing ? AppTheme.danger : AppDesign.accent,
            ),
            title: const Text('Cloud Sync'),
            subtitle: Text(subtitle),
            isThreeLine: queued > 0 || quarantined > 0,
            trailing: _isSyncing
                ? const SizedBox(
                    width: 24,
                    height: 24,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : IconButton(
                    icon: const Icon(CupertinoIcons.arrow_2_circlepath),
                    tooltip: 'Sync now',
                    onPressed: status.configured ? _syncNow : null,
                  ),
          ),
          if (quarantined > 0) ...[
            const Divider(height: 1, indent: 56),
            ListTile(
              leading: const Icon(
                CupertinoIcons.exclamationmark_triangle,
                color: AppDesign.warning,
              ),
              title: const Text('Rejected sync records'),
              subtitle: Text(
                '$quarantined record${quarantined == 1 ? '' : 's'} the cloud '
                'refused permanently. They are kept safely on this device — '
                'review, retry, or discard them here.',
              ),
              isThreeLine: true,
              trailing: const Icon(CupertinoIcons.chevron_right),
              onTap: _reviewQuarantined,
            ),
          ],
          if (_isOwner && status.authenticationFailed) ...[
            const Divider(height: 1, indent: 56),
            ListTile(
              leading: const Icon(CupertinoIcons.lock),
              title: const Text('Activate this device'),
              subtitle: const Text(
                'Paste the shop activation code once. Sales already recorded '
                "here stay, and every device's transactions download on the "
                'next sync.',
              ),
              isThreeLine: true,
              trailing: const Icon(CupertinoIcons.chevron_right),
              onTap: _isSyncing ? null : _activateThisDevice,
            ),
          ],
        ],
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
              onTap: _isSyncing ? null : _openDevicesScreen,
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
      if (_isOwner && widget.backend.shopProfile != null)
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
      if (_isOwner && widget.backend.shopProfile != null)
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
      if (widget.syncRuntime != null)
        _sectionCard(
          'Cloud sync',
          ValueListenableBuilder<dynamic>(
            valueListenable: widget.syncRuntime!.service.status,
            builder: (context, status, _) => _syncCard(status),
          ),
          key: const ValueKey('settings_sync'),
        ),
      if (_isOwner)
        _sectionCard(
          'Waiting for you and data',
          Column(
            children: [
              // A build without cloud can never send them: no row there.
              if (const bool.hasEnvironment('WHOLESALE_POS_API_URL') ||
                  _pendingStoreCorrupt) ...[
              // Persistent owner recovery for voids
              // recorded offline. Owner-gated by the enclosing
              // `_isOwner` block; the server re-verifies anyway.
              ListTile(
                leading: Icon(
                  _pendingStoreCorrupt
                      ? CupertinoIcons.exclamationmark_triangle
                      : CupertinoIcons.checkmark_seal,
                  color: _pendingStoreCorrupt || _pendingOwnerActions != 0
                      ? AppDesign.warning
                      : AppDesign.accent,
                ),
                title: const Text('Pending Owner Approvals'),
                subtitle: Text(
                  _pendingStoreCorrupt
                      ? 'Recovery record needs attention — '
                            'raw data preserved.'
                      : _pendingOwnerActions > 0
                      ? '$_pendingOwnerActions offline void'
                            '${_pendingOwnerActions == 1 ? '' : 's'} '
                            'waiting for cloud authorization.'
                      : _pendingOwnerActions == 0
                      ? 'No pending owner actions.'
                      : 'Checking…',
                ),
                trailing: _isReconcilingOwnerActions
                    ? const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : (_pendingOwnerActions != 0 || _pendingStoreCorrupt)
                    ? const Icon(CupertinoIcons.chevron_right)
                    : null,
                onTap:
                    (_pendingOwnerActions != 0 || _pendingStoreCorrupt) &&
                        !_isReconcilingOwnerActions
                    ? () => once(this, _authorizePendingOwnerActions)
                    : null,
              ),
              const Divider(height: 1, indent: 56),
              ],
              if (widget.driveBackup != null) ...[
                DriveBackupTile(
                  backup: widget.driveBackup!,
                  ownerId: widget.currentUser.id,
                ),
                const Divider(height: 1, indent: 56),
              ] else if (!_supportsLocalDataOps) ...[
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  child: Text(
                    'The daily Google Drive backup runs on a phone or PC.',
                  ),
                ),
                const Divider(height: 1, indent: 56),
              ],
              ListTile(
                leading: Icon(
                  CupertinoIcons.square_arrow_down,
                  color: AppDesign.accent,
                ),
                title: const Text('Export Data (Backup)'),
                subtitle: Text(
                  _isExporting && !_supportsLocalDataOps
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
                onTap: _isExporting ? null : _exportData,
              ),
              const Divider(height: 1, indent: 56),
              ListTile(
                key: const Key('settings_add_from_file'),
                leading: Icon(
                  CupertinoIcons.plus_square_on_square,
                  color: AppDesign.accent,
                ),
                title: const Text('Add items and customers'),
                subtitle: const Text(
                  'From a backup file, for all devices. Nothing is replaced.',
                ),
                trailing: _isAdding
                    ? const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(CupertinoIcons.chevron_right),
                onTap: _isAdding ? null : () => once(this, _addFromFile),
              ),
              const Divider(height: 1, indent: 56),
              if (_supportsLocalDataOps)
                ListTile(
                leading: const Icon(
                  CupertinoIcons.square_arrow_up,
                  color: AppDesign.warning,
                ),
                title: const Text('Restore Data (Import)'),
                trailing: _isImporting
                    ? const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(CupertinoIcons.chevron_right),
                onTap: _isImporting ? null : () => once(this, _importData),
              )
              else
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  child: Text('To bring back a backup, use a phone or PC.'),
                ),
            ],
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
                      'Wholesale POS • Database schema v${(widget.backend as LocalDataOpsProvider).localDataOps.schemaVersion}',
                      style: TextStyle(color: AppTheme.muted, fontSize: 12),
                    ),
                  ),
                )
              : Padding(
                  padding: const EdgeInsets.only(top: 18),
                  child: Center(
                    child: Text(
                      'Wholesale POS • Cloud (browser)',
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

/// Asks for the shop's activation code. The value is returned to the caller,
/// which redeems it — a code is a credential, so nothing is logged or shown
/// again once the device is activated.
class _ActivationCodeDialog extends StatefulWidget {
  const _ActivationCodeDialog();

  @override
  State<_ActivationCodeDialog> createState() => _ActivationCodeDialogState();
}

class _ActivationCodeDialogState extends State<_ActivationCodeDialog> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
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
      title: const Text('Activate this device'),
      content: MediaQuery(
        data: media.copyWith(viewInsets: EdgeInsets.zero),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 420, maxHeight: maxBodyHeight),
          child: SingleChildScrollView(
            clipBehavior: Clip.none,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Enter the activation code from your shop. This device joins '
                  "your shop's cloud account, so sales recorded on your other "
                  'phones and PCs appear here.',
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _controller,
                  autofocus: true,
                  textCapitalization: TextCapitalization.characters,
                  decoration: const InputDecoration(
                    labelText: 'Activation Code',
                  ),
                  onSubmitted: (value) => Navigator.of(context).pop(value),
                ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: const Text('Activate'),
        ),
      ],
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

/// Lists quarantined sync records with deliberate retry / discard actions.
/// Export is preserved: each row's full payload stays in the outbox table and
/// can be inspected; discarding is a separate, confirmed operator choice.
class _QuarantineReviewDialog extends StatefulWidget {
  final dynamic service;

  final String userId;
  final bool isOwner;

  const _QuarantineReviewDialog({
    required this.service,
    required this.userId,
    required this.isOwner,
  });

  @override
  State<_QuarantineReviewDialog> createState() =>
      _QuarantineReviewDialogState();
}

class _QuarantineReviewDialogState extends State<_QuarantineReviewDialog> {
  List<SyncOutboxEntry> _entries = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final entries = await widget.service.quarantinedEntries();
    if (mounted) {
      setState(() {
        _entries = entries;
        _loading = false;
      });
    }
  }

  Future<void> _retry(SyncOutboxEntry entry) async {
    final report = await widget.service.retryQuarantined([entry.id]);
    if (!mounted) return;
    final String message;
    if (!report.supported) {
      message =
          'This build cannot ask the cloud to re-check refused records. '
          'The record stays quarantined — keep it for review or discard it.';
    } else if (report.applied > 0) {
      message = 'The cloud accepted the record.';
    } else if (report.requeued > 0) {
      message = 'Sent back to the upload queue for another attempt.';
    } else if (report.missing > 0) {
      message =
          'The cloud has no staged copy of this record, so it stays '
          'quarantined. The owner can discard it.';
    } else {
      message = 'The cloud refused it again — see the reason below.';
    }
    await showResult(
      context,
      ok: report.applied > 0 || report.requeued > 0,
      title: 'Retry finished',
      detail: message,
    );
    await _reload();
  }

  Future<void> _discard(SyncOutboxEntry entry) async {
    final preview = await widget.service.previewDiscard(entry.id);
    if (!mounted) return;
    if (!preview.canDiscard) {
      await showResult(
        context,
        ok: false,
        title: "Can't be thrown away",
        detail: preview.message,
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Discard rejected record?'),
        content: Text(preview.message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Keep it'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await widget.service.discardQuarantined([entry.id], userId: widget.userId);
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Rejected sync records'),
      content: SizedBox(
        width: 420,
        child: _loading
            ? const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()),
              )
            : _entries.isEmpty
            ? const Text('No rejected records are being held.')
            : ListView.separated(
                shrinkWrap: true,
                itemCount: _entries.length,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (context, i) {
                  final e = _entries[i];
                  return ListTile(
                    dense: true,
                    leading: const Icon(
                      CupertinoIcons.exclamationmark_triangle,
                      color: AppDesign.warning,
                    ),
                    title: Text('${e.entityType} · ${e.entityId}'),
                    subtitle: Text(
                      '${e.lastError ?? 'rejected by server'}\n'
                      'queued ${e.createdAt.toLocal().toString().substring(0, 16)}',
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                    isThreeLine: true,
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          icon: const Icon(CupertinoIcons.arrow_clockwise),
                          tooltip: 'Retry upload',
                          onPressed: () => _retry(e),
                        ),
                        if (widget.isOwner)
                        IconButton(
                          icon: const Icon(CupertinoIcons.trash),
                          tooltip: 'Discard record',
                          onPressed: () => _discard(e),
                        ),
                      ],
                    ),
                  );
                },
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ],
    );
  }
}

/// Runs after a successful backup restore (UI-04).
///
/// The running sync loop and the signed-in session belong to the database
/// that was just replaced: sync stops for the life of the process, the saved
/// session is cleared, and every route is replaced by [RestoreCompleteScreen]
/// so nothing stale is written back before the app is reopened.
Future<void> lockAppAfterRestore({
  required NavigatorState navigator,
  required SessionStore session,
  dynamic syncService,
}) async {
  syncService?.halt();
  try {
    await session.clear();
  } catch (error, stackTrace) {
    // The restore itself succeeded; reopening still requires a sign-in check.
    AppLogger.failure(error, stackTrace);
  }
  // The blocker is never popped, so its future never completes.
  unawaited(
    navigator.pushAndRemoveUntil(
      PageRouteBuilder<void>(
        pageBuilder: (_, _, _) => const RestoreCompleteScreen(),
      ),
      (_) => false,
    ),
  );
}

/// Shown after a successful backup restore (UI-04). The app has no in-process
/// restart path, so the operator must close and reopen it; this screen cannot
/// be dismissed.
class RestoreCompleteScreen extends StatelessWidget {
  const RestoreCompleteScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return const PopScope(
      canPop: false,
      child: Scaffold(
        body: Center(
          child: Padding(
            padding: EdgeInsets.all(32),
            child: Text(
              'Restore complete. Close and reopen the app.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
            ),
          ),
        ),
      ),
    );
  }
}
