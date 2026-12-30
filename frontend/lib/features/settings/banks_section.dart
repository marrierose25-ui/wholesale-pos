import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart' show ShopProfile;

import '../../core/backend/app_backend.dart';
import '../../core/feedback/feedback.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';

/// Owner-only list of the banks a payment window asks about. A payment keeps
/// the name it was saved with, so removing a bank changes no old payment.
class BanksSection extends StatefulWidget {
  final AppBackend backend;
  final String userId;

  const BanksSection({super.key, required this.backend, required this.userId});

  @override
  State<BanksSection> createState() => _BanksSectionState();
}

class _BanksSectionState extends State<BanksSection> {
  final _name = TextEditingController();
  List<String> _banks = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final profile = await widget.backend.shopProfile!.get();
      if (mounted) setState(() => _banks = profile?.banks ?? const []);
    } catch (_) {
      // The list stays empty; saving reads it again and reports a problem.
    }
  }

  /// Reads the row again first, so the shop's other details and a bank added
  /// on another device are kept.
  Future<bool> _save(
    List<String> Function(List<String> banks) change,
    String done,
  ) async {
    final repo = widget.backend.shopProfile!;
    final saved = await runAction<List<String>>(
      context,
      action: () async {
        final now = await repo.get() ?? ShopProfile(updatedAt: DateTime.now());
        final banks = change(now.banks);
        await repo.save(now.copyWith(banks: banks), userId: widget.userId);
        return banks;
      },
      successTitle: done,
      failTitle: 'Banks not saved',
    );
    if (saved == null || !mounted) return false;
    setState(() => _banks = saved);
    return true;
  }

  Future<void> _add() async {
    final name = _name.text.trim();
    if (await _save((banks) {
      if (banks.any((b) => b.toLowerCase() == name.toLowerCase())) {
        throw Exception('$name is already in the list.');
      }
      return [...banks, name];
    }, 'Bank added')) {
      _name.clear();
    }
  }

  Future<void> _rename(String bank) async {
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => _RenameBankDialog(initial: bank),
    );
    if (name == null || name.isEmpty || name == bank || !mounted) return;
    await _save((banks) {
      if (banks.any((b) => b != bank && b.toLowerCase() == name.toLowerCase())) {
        throw Exception('$name is already in the list.');
      }
      return [
        for (final b in banks)
          if (b == bank) name else b,
      ];
    }, 'Bank renamed');
  }

  Future<void> _remove(String bank) async {
    final ok = await confirmAction(
      context,
      title: 'Remove $bank?',
      message: 'Payments already saved with it keep its name.',
      confirmLabel: 'Remove',
      danger: true,
    );
    if (!ok || !mounted) return;
    await _save((banks) => [
      for (final b in banks)
        if (b != bank) b,
    ], 'Bank removed');
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (_banks.isEmpty)
        Text(
          'Add the banks you are paid through. Every bank payment then asks '
          'which one the money went into.',
          style: AppDesign.body(color: AppDesign.textMuted, fontSize: 13),
        ),
      for (final bank in _banks)
        Row(
          children: [
            Expanded(
              child: Text(
                bank,
                style: AppDesign.body(
                  color: AppDesign.textStrong,
                  fontSize: 14.5,
                ),
              ),
            ),
            IconButton(
              icon: const Icon(CupertinoIcons.pencil, size: 18),
              tooltip: 'Rename $bank',
              onPressed: () => _rename(bank),
            ),
            IconButton(
              icon: const Icon(CupertinoIcons.trash, size: 18),
              color: AppDesign.amountRed,
              tooltip: 'Remove $bank',
              onPressed: () => _remove(bank),
            ),
          ],
        ),
      const SizedBox(height: 10),
      Row(
        children: [
          Expanded(
            child: KitTextField(
              fieldKey: const Key('bank_name'),
              controller: _name,
              hint: 'Bank name',
              onChanged: (_) => setState(() {}),
            ),
          ),
          const SizedBox(width: 10),
          BusyButton(
            key: const Key('bank_add'),
            label: 'Add bank',
            onPressed: _name.text.trim().isEmpty || _name.text.trim().length > 60
                ? null
                : _add,
          ),
        ],
      ),
    ],
  );
}

class _RenameBankDialog extends StatefulWidget {
  final String initial;
  const _RenameBankDialog({required this.initial});

  @override
  State<_RenameBankDialog> createState() => _RenameBankDialogState();
}

class _RenameBankDialogState extends State<_RenameBankDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Rename bank'),
    content: TextField(
      controller: _controller,
      autofocus: true,
      maxLength: 60,
      decoration: const InputDecoration(
        labelText: 'Bank name',
        counterText: '',
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
        child: const Text('Save'),
      ),
    ],
  );
}
