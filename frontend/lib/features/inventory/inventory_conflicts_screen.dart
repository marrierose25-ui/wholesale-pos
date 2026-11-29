import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import '../../core/theme/app_theme.dart';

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
          _error = error.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _acknowledge(InventorySyncConflict conflict) async {
    final noteController = TextEditingController();
    final note = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Acknowledge stock discrepancy'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Sale ${conflict.receiptNumber} · ${conflict.productName}\n'
              'Store: ${conflict.storeName}\n'
              'Requested: ${conflict.requestedMilliunits} milliunits · '
              'Cloud available: ${conflict.availableMilliunits ?? 0}.',
            ),
            const SizedBox(height: 12),
            const Text(
              'This records the owner decision and releases the sync hold. '
              'It does not change the stock balance or mark the rejected '
              'movement as applied. Verify and correct physical stock separately.',
            ),
            const SizedBox(height: 12),
            TextField(
              controller: noteController,
              minLines: 2,
              maxLines: 4,
              decoration: const InputDecoration(
                labelText: 'Resolution note (required)',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, noteController.text.trim()),
            child: const Text('Acknowledge'),
          ),
        ],
      ),
    );
    noteController.dispose();
    if (note == null || note.isEmpty || !mounted) return;

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.repository.resolveConflict(
        conflictId: conflict.id,
        note: note,
      );
      final remaining = await widget.repository.listConflicts();
      if (mounted) setState(() => _conflicts = remaining);
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppBar(
        title: const Text('Inventory sync conflicts'),
        actions: [
          IconButton(
            onPressed: _busy || _loading ? null : _load,
            icon: const Icon(CupertinoIcons.refresh),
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
                            onPressed: () => _acknowledge(conflict),
                            child: const Text('Review and acknowledge'),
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
