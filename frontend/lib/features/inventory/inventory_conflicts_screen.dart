import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import '../../core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/feedback/friendly_error.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// Owner-only view for cloud-rejected inventory movements. Acknowledging a
/// conflict records an operator decision; it never changes stock.
class InventoryConflictsScreen extends StatefulWidget {
  final InventoryConflictRepository repository;
  final User currentUser;

  const InventoryConflictsScreen({
    super.key,
    required this.repository,
    required this.currentUser,
  });

  @override
  State<InventoryConflictsScreen> createState() =>
      _InventoryConflictsScreenState();
}

class _InventoryConflictsScreenState extends State<InventoryConflictsScreen> {
  List<InventorySyncConflict> _conflicts = const [];
  bool _loading = true;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<bool> _authenticate() async {
    final repository = widget.repository;
    if (!repository.requiresOwnerAuthentication) return true;

    final username = TextEditingController();
    final password = TextEditingController();
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Cloud owner sign-in'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Sign in with the cloud owner account to review inventory '
              'synchronization conflicts.',
            ),
            const SizedBox(height: 12),
            TextField(
              controller: username,
              decoration: const InputDecoration(labelText: 'Username'),
            ),
            TextField(
              controller: password,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Password'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Sign in'),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) {
      username.dispose();
      password.dispose();
      return false;
    }
    try {
      await repository.authenticateOwner(
        username: username.text.trim(),
        password: password.text,
      );
      return true;
    } finally {
      username.dispose();
      password.dispose();
    }
  }

  Future<void> _load() async {
    if (widget.currentUser.role != 'OWNER') {
      setState(() {
        _loading = false;
        _error = 'Only the owner can review inventory conflicts.';
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      if (!await _authenticate()) {
        if (mounted) setState(() => _loading = false);
        return;
      }
      final conflicts = await widget.repository.listConflicts();
      if (mounted) {
        setState(() {
          _conflicts = conflicts;
          _loading = false;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = friendlyError(error);
          _loading = false;
        });
      }
    }
  }

  Future<void> _reconcile(InventorySyncConflict conflict) async {
    final countController = TextEditingController();
    final noteController = TextEditingController();
    String? dialogError;
    final result = await showDialog<({int counted, String note})>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: const Text('Reconcile physical stock'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Sale ${conflict.receiptNumber} · ${conflict.productName}\\n'
                  'Store: ${conflict.storeName}\\n'
                  'Rejected quantity: '
                  '${MoneyUtils.milliunitsToString(conflict.requestedMilliunits)} '
                  '${conflict.productUnit}.\\n'
                  'Cloud balance before reconciliation: '
                  '${MoneyUtils.milliunitsToString(conflict.availableMilliunits ?? 0)} '
                  '${conflict.productUnit}.',
                ),
                const SizedBox(height: 14),
                const Text(
                  'Before counting, pause sales on all tills and sync every '
                  'register. The server blocks reconciliation while another '
                  'pushed sale for this item is still pending. Then count the '
                  'physical stock in this store. The balance will be set to '
                  'that count in a separate audited adjustment; the rejected '
                  'sale movement remains rejected.',
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: countController,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: InputDecoration(
                    labelText:
                        'Actual on-hand quantity (${conflict.productUnit})',
                    hintText: 'Enter the physical count',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: noteController,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(
                    labelText: 'Reconciliation note (required)',
                  ),
                ),
                if (dialogError != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    dialogError!,
                    style: const TextStyle(color: AppTheme.danger),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                final counted = MoneyUtils.stringToMilliunits(
                  countController.text,
                );
                final note = noteController.text.trim();
                if (counted == null) {
                  setDialogState(
                    () => dialogError =
                        'Enter a non-negative quantity with up to 3 decimals.',
                  );
                  return;
                }
                if (note.isEmpty) {
                  setDialogState(
                    () => dialogError = 'A reconciliation note is required.',
                  );
                  return;
                }
                Navigator.pop(
                  dialogContext,
                  (counted: counted, note: note),
                );
              },
              child: const Text('Reconcile stock'),
            ),
          ],
        ),
      ),
    );
    countController.dispose();
    noteController.dispose();
    if (result == null || !mounted) return;

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.repository.resolveConflict(
        conflictId: conflict.id,
        countedOnHandMilliunits: result.counted,
        note: result.note,
      );
      final remaining = await widget.repository.listConflicts();
      if (mounted) setState(() => _conflicts = remaining);
    } catch (error) {
      if (mounted) setState(() => _error = friendlyError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppTopBar(
        title: 'Inventory sync conflicts',
        actions: [
          RoundIconButton(
            onTap: _busy || _loading ? null : _load,
            icon: CupertinoIcons.refresh,
            tooltip: 'Refresh',
          ),
        ],
      ),
      body: _loading || _busy
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: AppTheme.danger),
                ),
              ),
            )
          : _conflicts.isEmpty
          ? const Center(child: Text('There are no open inventory conflicts.'))
          : ListView.separated(
              padding: const EdgeInsets.all(16),
              itemCount: _conflicts.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              itemBuilder: (context, index) {
                final conflict = _conflicts[index];
                return Card(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${conflict.receiptNumber} · ${conflict.productName}',
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                        const SizedBox(height: 4),
                        Text('${conflict.storeName} · ${conflict.reasonCode}'),
                        const SizedBox(height: 6),
                        Text(conflict.details),
                        const SizedBox(height: 12),
                        Align(
                          alignment: Alignment.centerRight,
                          child: FilledButton.tonal(
                            onPressed: () => _reconcile(conflict),
                            child: const Text('Count and reconcile stock'),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }
}
