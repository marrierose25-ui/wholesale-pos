import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import '../../core/feedback/feedback.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';

/// Add or edit a customer (name, phone, notes) with the duplicate-phone
/// warning. Returns true when something was saved.
Future<bool> showCustomerEditor(
  BuildContext context, {
  required CreditRepository credit,
  PosCustomer? existing,
  List<PosCustomer> others = const [],
  String? ownerId,
}) async {
  final saved = await showDialog<bool>(
    context: context,
    builder: (_) => _CustomerEditorDialog(
      credit: credit,
      existing: existing,
      others: others,
      ownerId: ownerId,
    ),
  );
  return saved == true;
}

class _CustomerEditorDialog extends StatefulWidget {
  final CreditRepository credit;
  final PosCustomer? existing;
  final List<PosCustomer> others;
  final String? ownerId;

  const _CustomerEditorDialog({
    required this.credit,
    required this.existing,
    required this.others,
    this.ownerId,
  });

  @override
  State<_CustomerEditorDialog> createState() => _CustomerEditorDialogState();
}

class _CustomerEditorDialogState extends State<_CustomerEditorDialog> {
  /// One id for every press: a save whose answer got lost must not add the
  /// customer twice.
  final String _newId = const Uuid().v4();
  late final _name = TextEditingController(text: widget.existing?.name ?? '');
  late final _phone = TextEditingController(
    text: widget.existing?.phone ?? '',
  );
  late final _notes = TextEditingController(
    text: widget.existing?.notes ?? '',
  );
  String? _error;

  Future<void> _delete() async {
    final customer = widget.existing;
    final owner = widget.ownerId;
    if (customer == null || owner == null) return;
    final confirmed = await confirmAction(context, title: 'Delete customer?',
      message: customer.name, confirmLabel: 'Delete', danger: true);
    if (!confirmed || !mounted) return;
    final navigator = Navigator.of(context);
    try {
      await widget.credit.deleteCustomer(customer.id, actorUserId: owner);
      if (mounted) navigator.pop(true);
    } catch (e) {
      if (mounted) setState(() => _error = friendlyError(e));
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _notes.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    final phone = _phone.text.trim();
    final notes = _notes.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'A customer needs a name.');
      return;
    }
    final existing = widget.existing;
    final duplicate = phone.isEmpty
        ? null
        : widget.others
              .where((c) => c.id != existing?.id && c.phone == phone)
              .firstOrNull;
    final navigator = Navigator.of(context);
    try {
      await widget.credit.saveCustomer(
        PosCustomer(
          id: existing?.id ?? _newId,
          name: name,
          phone: phone.isEmpty ? null : phone,
          notes: notes.isEmpty ? null : notes,
          customerNo: existing?.customerNo,
          createdAt: existing?.createdAt ?? DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      );
    } catch (e) {
      if (mounted) {
        await showResult(
          context,
          ok: false,
          title: 'Customer not saved',
          detail: friendlyError(e),
        );
      }
      return;
    }
    if (!mounted) return;
    await showResult(
      context,
      ok: true,
      title: existing == null ? 'Customer added' : 'Customer saved',
      detail: duplicate == null
          ? name
          : 'Phone also belongs to ${duplicate.numberLabel} '
                '(${duplicate.name}).',
    );
    navigator.pop(true);
  }

  @override
  Widget build(BuildContext context) {
    return KitDialog(
      title: widget.existing == null ? 'New customer' : 'Edit customer',
      badge: widget.existing == null
          ? null
          : StatusChip(widget.existing!.numberLabel, tone: StatusTone.blue),
      body: [
        const KitLabel('Name'),
        KitTextField(
          fieldKey: const ValueKey('customer_name'),
          controller: _name,
          hint: 'Customer name',
          onChanged: (_) => setState(() => _error = null),
        ),
        const SizedBox(height: 10),
        const KitLabel('Phone (optional)'),
        KitTextField(
          fieldKey: const ValueKey('customer_phone'),
          controller: _phone,
          hint: '09…',
        ),
        const SizedBox(height: 10),
        const KitLabel('Notes (optional)'),
        KitTextField(controller: _notes, hint: 'Notes'),
        if (_error != null) ...[
          const SizedBox(height: 10),
          Text(
            _error!,
            style: TextStyle(color: AppDesign.amountRed, fontSize: 12),
          ),
        ],
      ],
      actions: [
        if (widget.ownerId != null && widget.existing != null &&
            widget.existing!.id != 'walk-in' && widget.existing!.id != 'giveaway')
          TextButton(onPressed: _delete, child: const Text('Delete')),
        BusyButton(
          label: 'Cancel',
          style: BusyButtonStyle.outline,
          onPressed: () async => Navigator.of(context).pop(false),
        ),
        BusyButton(
          key: const ValueKey('customer_save'),
          label: 'Save',
          onPressed: _save,
        ),
      ],
    );
  }
}
