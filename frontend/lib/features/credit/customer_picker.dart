import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:uuid/uuid.dart';

import '../../core/theme/app_design.dart';
import '../purchasing/purchasing_common.dart';

/// The tappable customer field shared by the sale checkout and the bulk
/// order editor: shows the picked customer (or [hint]) and opens
/// [pickPosCustomer] on tap.
class CustomerPickerField extends StatelessWidget {
  final PosCustomer? customer;
  final String? hint;
  final VoidCallback? onTap;

  const CustomerPickerField({
    super.key,
    required this.customer,
    this.hint,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppDesign.radiusCard),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: AppDesign.cardSoft,
          borderRadius: BorderRadius.circular(AppDesign.radiusCard),
          border: Border.all(
            color: customer == null ? AppDesign.warning : AppDesign.stroke,
          ),
        ),
        child: Row(
          children: [
            Icon(
              CupertinoIcons.person,
              size: 18,
              color: customer == null ? AppDesign.warning : AppDesign.textLo,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                customer?.name ?? hint ?? 'Select customer',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: customer == null
                      ? AppDesign.warning
                      : AppDesign.textHi,
                  fontSize: 14,
                  fontWeight: customer == null
                      ? FontWeight.w600
                      : FontWeight.w400,
                ),
              ),
            ),
            Icon(
              CupertinoIcons.chevron_down,
              size: 16,
              color: AppDesign.textLo,
            ),
          ],
        ),
      ),
    );
  }
}

/// Opens the customer picker anchored at [anchorContext]: the directory
/// list plus a "New customer" entry that creates the record through
/// [credit] and returns it. Returns null when the picker is dismissed.
Future<PosCustomer?> pickPosCustomer(
  BuildContext anchorContext, {
  required CreditRepository credit,
  required List<PosCustomer> customers,
  PosCustomer? selected,
}) async {
  final newCustomer = PosCustomer(
    id: '',
    name: '',
    createdAt: DateTime.utc(1970),
  );
  final picked = await showAnchoredPanel<PosCustomer>(
    context: anchorContext,
    panelBuilder: (panelContext, close) => AnchoredOptionsPanel<PosCustomer>(
      options: [
        for (final c in customers)
          AnchoredOption(
            value: c,
            title: c.name,
            subtitle: (c.phone == null || c.phone!.isEmpty)
                ? c.numberLabel
                : '${c.numberLabel} · ${c.phone}',
            leading: Icon(
              CupertinoIcons.person,
              size: 16,
              color: AppDesign.textLo,
            ),
            selected: selected?.id == c.id,
          ),
        AnchoredOption(
          value: newCustomer,
          title: 'New customer',
          leading: Icon(
            CupertinoIcons.person_badge_plus,
            size: 16,
            color: AppDesign.accent,
          ),
        ),
      ],
      close: close,
    ),
  );
  if (picked == null || !anchorContext.mounted) return null;
  if (picked.id.isNotEmpty) return picked;
  return await _createPosCustomer(anchorContext, credit);
}

Future<PosCustomer?> _createPosCustomer(
  BuildContext context,
  CreditRepository credit,
) async {
  final nameController = TextEditingController();
  final phoneController = TextEditingController();
  final created = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('New credit customer'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: nameController,
            autofocus: true,
            decoration: purchasingInputDecoration('Name'),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: phoneController,
            decoration: purchasingInputDecoration('Phone (optional)'),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('Save'),
        ),
      ],
    ),
  );
  final name = nameController.text.trim();
  final phone = phoneController.text.trim();
  nameController.dispose();
  phoneController.dispose();
  if (created != true) return null;
  final id = const Uuid().v4();
  try {
    await credit.saveCustomer(
      PosCustomer(
        id: id,
        name: name,
        phone: phone.isEmpty ? null : phone,
        createdAt: DateTime.now(),
      ),
    );
    final customers = await credit.listCustomers();
    for (final c in customers) {
      if (c.id == id) return c;
    }
  } catch (_) {
    // The caller shows its own error state; a failed create returns null.
  }
  return null;
}
