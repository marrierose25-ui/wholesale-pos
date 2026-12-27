import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/backup/drive_backup.dart';
import '../../core/feedback/feedback.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';

/// Settings: the owner's daily backup in Google Drive.
class DriveBackupTile extends StatefulWidget {
  final DriveBackup backup;
  final String ownerId;

  const DriveBackupTile({
    super.key,
    required this.backup,
    required this.ownerId,
  });

  @override
  State<DriveBackupTile> createState() => _DriveBackupTileState();
}

class _DriveBackupTileState extends State<DriveBackupTile> {
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(widget.backup.load());
  }

  Future<void> _connect() async {
    final DriveCode code;
    try {
      code = await widget.backup.startConnect();
    } catch (e) {
      if (!mounted) return;
      await showResult(
        context,
        ok: false,
        title: 'Google Drive not connected',
        detail: friendlyError(e),
      );
      return;
    }
    if (!mounted) return;
    final connected = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _DriveCodeDialog(backup: widget.backup, code: code),
    );
    if (connected == true && mounted) await _backUp();
  }

  Future<void> _backUp() async {
    setState(() => _busy = true);
    await runAction<bool>(
      context,
      action: () async {
        await widget.backup.backUpNow(widget.ownerId);
        return true;
      },
      successTitle: 'Backup saved',
      successDetail: (_) => 'It is in Google Drive, in the folder '
          '"${DriveBackup.folderName}".',
      failTitle: 'Backup not saved',
    );
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _disconnect() async {
    final ok = await confirmAction(
      context,
      title: 'Disconnect Google Drive?',
      message:
          'The daily backup stops. The backups already in Google Drive stay '
          'there.',
      confirmLabel: 'Disconnect',
      danger: true,
    );
    if (ok) await widget.backup.disconnect();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: widget.backup.state,
    builder: (context, s, _) {
      final last = s.lastAt == null
          ? 'No backup yet'
          : 'Last backup: ${formatAddisDateTime(s.lastAt!)}';
      return ListTile(
        leading: Icon(
          s.error != null
              ? CupertinoIcons.exclamationmark_triangle
              : CupertinoIcons.cloud_upload,
          color: s.error != null ? AppDesign.warning : AppDesign.accent,
        ),
        title: const Text('Google Drive backup'),
        subtitle: Text(
          s.connected
              ? [
                  'Every day${s.email == null ? '' : ' to ${s.email}'}. $last',
                  ?s.error,
                ].join('\n')
              : s.error ?? 'Saves the shop every day to your own Google Drive.',
        ),
        trailing: _busy
            ? const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : s.connected
            ? MoreMenu(
                tooltip: 'Backup options',
                items: [
                  MoreMenuItem(label: 'Back up now', onTap: _backUp),
                  MoreMenuItem(
                    label: 'Disconnect',
                    danger: true,
                    onTap: _disconnect,
                  ),
                ],
              )
            : const Icon(CupertinoIcons.chevron_right),
        onTap: _busy || s.connected ? null : () => once(this, _connect),
      );
    },
  );
}

class _DriveCodeDialog extends StatefulWidget {
  final DriveBackup backup;
  final DriveCode code;

  const _DriveCodeDialog({required this.backup, required this.code});

  @override
  State<_DriveCodeDialog> createState() => _DriveCodeDialogState();
}

class _DriveCodeDialogState extends State<_DriveCodeDialog> {
  Timer? _timer;
  String? _error;

  @override
  void initState() {
    super.initState();
    _wait();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  // One second more than Google asks for, so it never says "too fast".
  void _wait() => _timer = Timer(
    widget.code.interval + const Duration(seconds: 1),
    _check,
  );

  Future<void> _check() async {
    try {
      final done = await widget.backup.checkConnect(widget.code);
      if (!mounted) {
        // Closed while Google was answering: the person said no here.
        if (done) await widget.backup.disconnect();
        return;
      }
      if (done) {
        Navigator.of(context).pop(true);
      } else {
        _wait();
      }
    } on Exception catch (e) {
      if (!mounted) return;
      final text = '$e';
      if (text.startsWith('Exception: ')) {
        setState(() => _error = friendlyError(e));
      } else {
        _wait(); // No connection for a moment.
      }
    }
  }

  @override
  Widget build(BuildContext context) => KitDialog(
    title: 'Connect Google Drive',
    body: [
      Text(
        'On your phone or computer open this page, sign in to your Google '
        'account and type the code:',
        style: TextStyle(color: AppDesign.textSecondary, fontSize: 13.5),
      ),
      const SizedBox(height: 14),
      SelectableText(
        widget.code.url.replaceFirst('https://www.', ''),
        style: TextStyle(
          color: AppDesign.primary,
          fontSize: 17,
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: 10),
      SelectableText(
        widget.code.userCode,
        style: AppDesign.data(
          fontSize: 28,
          weight: FontWeight.w700,
          color: AppDesign.textStrong,
        ),
      ),
      const SizedBox(height: 14),
      Text(
        _error ?? 'Waiting for your yes…',
        style: TextStyle(
          color: _error == null ? AppDesign.textSecondary : AppDesign.danger,
          fontSize: 13.5,
        ),
      ),
    ],
    actions: [
      BusyButton(
        label: _error == null ? 'Cancel' : 'Close',
        style: BusyButtonStyle.outline,
        onPressed: () async => Navigator.of(context).pop(false),
      ),
    ],
  );
}
