import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../../core/backend/native_backend.dart';
import '../../core/backend/settings_extras.dart';
import '../../core/backup/drive_backup.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/app_theme.dart';
import '../../core/sync/sync_runtime.dart';
import '../../core/sync/sync_service.dart';
import '../../core/sync/sync_status.dart';
import 'drive_backup_tile.dart';

import 'package:wholesale_pos_app/core/feedback/feedback.dart';

/// The content of the "Cloud sync" card on a phone or PC.
class DeviceSyncSection extends StatefulWidget {
  final NativeBackend backend;
  final User user;
  final SyncRuntime runtime;

  const DeviceSyncSection({
    super.key,
    required this.backend,
    required this.user,
    required this.runtime,
  });

  @override
  State<DeviceSyncSection> createState() => _DeviceSyncSectionState();
}

class _DeviceSyncSectionState extends State<DeviceSyncSection> {
  bool _isSyncing = false;

  bool get _isOwner => widget.user.role == 'OWNER';

  /// One manual cycle, forced to download as well as upload. The regular timer
  /// pulls every couple of minutes, so this is the "I want it now" action.
  Future<void> _syncNow() async {
    if (_isSyncing) return;
    setState(() => _isSyncing = true);
    try {
      final result = await widget.runtime.service.syncNow(forcePull: true);
      if (!mounted) return;
      final status = widget.runtime.service.status.value;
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
    final localData = widget.backend.localDataOps;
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

      final sync = await widget.runtime.service.syncNow(forcePull: true);
      if (!mounted) return;
      final applied = sync.applied;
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
    final service = widget.runtime.service;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => _QuarantineReviewDialog(
        service: service,
        userId: widget.user.id,
        isOwner: widget.user.mayDo('refused_drop'),
      ),
    );
  }

  Widget _syncCard(SyncStatus status) {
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

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<SyncStatus>(
      valueListenable: widget.runtime.service.status,
      builder: (context, status, _) => _syncCard(status),
    );
  }
}

/// The owner's data tiles on a phone or PC. [top] holds Pending Owner
/// Approvals, Drive and Export; the Restore tile is the bottom part, because
/// "Add items and customers" sits between them on the page.
class DeviceDataTiles extends StatefulWidget {
  final NativeBackend backend;
  final User user;
  final DriveBackup? driveBackup;
  final SyncRuntime? runtime;
  final Future<SettingsBoot> Function()? boot;
  final bool top;

  const DeviceDataTiles({
    super.key,
    required this.backend,
    required this.user,
    this.driveBackup,
    this.runtime,
    this.boot,
    this.top = true,
  });

  @override
  State<DeviceDataTiles> createState() => _DeviceDataTilesState();
}

class _DeviceDataTilesState extends State<DeviceDataTiles> {
  bool _isExporting = false;
  bool _isImporting = false;
  int _pendingOwnerActions = 0;
  bool _pendingStoreCorrupt = false;
  bool _isReconcilingOwnerActions = false;

  bool get _isOwner => widget.user.role == 'OWNER';

  @override
  void initState() {
    super.initState();
    if (widget.top && widget.boot != null) {
      _loadBootstrap(widget.boot!);
    }
  }

  Future<void> _loadBootstrap(Future<SettingsBoot> Function() boot) async {
    final b = await boot();
    if (!mounted) return;
    setState(() {
      _pendingOwnerActions = b.pendingOwnerActions;
      _pendingStoreCorrupt = b.pendingOwnerActionsCorrupt;
    });
  }

  /// Persistent owner recovery entry point. Loads the durable
  /// pending-transition count (and corruption state) so the owner can retry
  /// authorization any time — after restart, deferral, or a missing cloud
  /// target that has since synced.
  Future<void> _refreshPendingOwnerActions() async {
    if (!_isOwner) {
      return;
    }
    try {
      final status = await widget.backend.pendingOwnerActionStatus();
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
    if (_isReconcilingOwnerActions) {
      return; // single-flight: no parallel flows
    }
    final reconciler = await widget.backend.ownerActionReconciler();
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

  Future<void> _exportData() async {
    setState(() => _isExporting = true);
    try {
      final localData = widget.backend.localDataOps;
      final path = await localData.exportBackup(userId: widget.user.id);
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

  Future<void> _importData() async {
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
      final localData = widget.backend.localDataOps;
      await localData.restoreBackup(file.path, userId: widget.user.id);
      // UI-04: the running sync loop and the signed-in session belong to the
      // database that was just replaced. Stop syncing, forget the session and
      // block the app until it is reopened, so nothing stale is written back.
      if (!mounted) return;
      await lockAppAfterRestore(
        navigator: Navigator.of(context, rootNavigator: true),
        session: widget.backend.session,
        syncService: widget.runtime?.service,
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

  Widget _pendingTile() {
    return ListTile(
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
      onTap: (_pendingOwnerActions != 0 || _pendingStoreCorrupt) &&
              !_isReconcilingOwnerActions
          ? () => once(this, _authorizePendingOwnerActions)
          : null,
    );
  }

  Widget _exportTile() {
    return ListTile(
      leading: Icon(
        CupertinoIcons.square_arrow_down,
        color: AppDesign.accent,
      ),
      title: const Text('Export Data (Backup)'),
      subtitle: const Text(
        'Owner only. The file holds all sales and customers, '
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
    );
  }

  Widget _restoreTile() {
    return ListTile(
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
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.top) return _restoreTile();
    return Column(
      children: [
        // A build without cloud can never send them: no row there.
        if (widget.user.role == 'OWNER' &&
            (const bool.hasEnvironment('WHOLESALE_POS_API_URL') ||
                _pendingStoreCorrupt)) ...[
          // Persistent owner recovery for voids recorded offline. Owner-gated
          // by the enclosing owner section; the server re-verifies anyway.
          _pendingTile(),
          const Divider(height: 1, indent: 56),
        ],
        if (widget.user.role == 'OWNER' && widget.driveBackup != null) ...[
          DriveBackupTile(
            backup: widget.driveBackup!,
            ownerId: widget.user.id,
          ),
          const Divider(height: 1, indent: 56),
        ],
        _exportTile(),
      ],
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

/// Lists quarantined sync records with deliberate retry / discard actions.
/// Export is preserved: each row's full payload stays in the outbox table and
/// can be inspected; discarding is a separate, confirmed operator choice.
class _QuarantineReviewDialog extends StatefulWidget {
  final SyncService service;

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
  SyncService? syncService,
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
