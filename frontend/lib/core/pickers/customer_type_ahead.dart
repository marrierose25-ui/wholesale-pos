import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:uuid/uuid.dart';

import '../feedback/feedback.dart';
import '../theme/app_design.dart';
import '../theme/ui_kit/form_kit.dart';

/// True when [customer] matches [query] by name, phone or number. "C-0005",
/// "0005" and "5" all find customer number 5 (round-2 search rule).
bool customerMatches(PosCustomer customer, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return true;
  if (customer.name.toLowerCase().contains(q)) return true;
  if ((customer.phone ?? '').toLowerCase().contains(q)) return true;
  final no = customer.customerNo;
  if (no != null) {
    final digits = q.startsWith('c-') ? q.substring(2) : q;
    final parsed = int.tryParse(digits);
    if (parsed != null && parsed == no) return true;
    if (customer.numberLabel.toLowerCase().contains(q)) return true;
  }
  return false;
}

/// "C-0012 · 0911 223 344" (either part may be missing).
String customerSubline(PosCustomer customer) {
  final parts = <String>[
    if ((customer.phone ?? '').isNotEmpty) customer.phone!,
    if (customer.customerNo != null) customer.numberLabel,
  ];
  return parts.join(' · ');
}

/// Shared customer picker (Round 3, D1). Shows the chosen customer as a chip
/// (avatar, name, phone · number, "Change"); "Change" turns it into a
/// type-ahead over saved customers with "+ New customer" as the last option.
/// Used by POS, bulk orders and anywhere a customer is chosen.
class CustomerTypeAhead extends StatefulWidget {
  final CreditRepository? credit;
  final List<PosCustomer> customers;
  final PosCustomer? selected;
  final ValueChanged<PosCustomer> onChanged;

  /// Fired after "+ New customer" saved a customer, so the caller can add it
  /// to its list.
  final ValueChanged<PosCustomer>? onCreated;
  final bool locked;
  final String hint;

  /// Optional disabled rows: customer id -> reason shown greyed out
  /// (e.g. "Already in Jigjiga" when adding to the faktur list).
  final Map<String, String> disabledReasons;

  const CustomerTypeAhead({
    super.key,
    required this.credit,
    required this.customers,
    required this.selected,
    required this.onChanged,
    this.onCreated,
    this.locked = false,
    this.hint = 'Type a name, phone or customer number',
    this.disabledReasons = const {},
  });

  @override
  State<CustomerTypeAhead> createState() => _CustomerTypeAheadState();
}

class _CustomerTypeAheadState extends State<CustomerTypeAhead> {
  /// The "+ New customer" option; its name is what was typed so far.
  static PosCustomer _newOption(String typed) =>
      PosCustomer(id: '', name: typed, createdAt: DateTime.utc(1970));

  bool _editing = false;

  @override
  void didUpdateWidget(covariant CustomerTypeAhead oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selected == null && !_editing) _editing = true;
  }

  @override
  void initState() {
    super.initState();
    _editing = widget.selected == null;
  }

  Future<void> _picked(PosCustomer customer) async {
    if (customer.id.isNotEmpty &&
        widget.disabledReasons.containsKey(customer.id)) {
      return;
    }
    if (customer.id.isEmpty) {
      final credit = widget.credit;
      if (credit == null) return;
      final created = await createPosCustomer(
        context,
        credit,
        name: customer.name.trim(),
      );
      if (created == null || !mounted) return;
      widget.onCreated?.call(created);
      widget.onChanged(created);
      setState(() => _editing = false);
      return;
    }
    widget.onChanged(customer);
    setState(() => _editing = false);
  }

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    if (!_editing && selected != null) {
      return Container(
        constraints: const BoxConstraints(minHeight: 46),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: AppDesign.fieldFill,
          borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
          border: Border.all(color: AppDesign.fieldBorder),
        ),
        child: Row(
          children: [
            _Avatar(name: selected.name),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    selected.name,
                    softWrap: true,
                    style: TextStyle(
                      color: AppDesign.textStrong,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                  if (customerSubline(selected).isNotEmpty)
                    Text(
                      customerSubline(selected),
                      softWrap: true,
                      style: TextStyle(
                        color: AppDesign.textMuted,
                        fontSize: 11.5,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                ],
              ),
            ),
            if (!widget.locked)
              TextButton(
                key: const Key('customer_change'),
                onPressed: () => setState(() => _editing = true),
                child: Text(
                  'Change',
                  style: TextStyle(
                    color: AppDesign.textSecondary,
                    fontSize: 13,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
          ],
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) => RawAutocomplete<PosCustomer>(
        displayStringForOption: (c) => c.name,
        optionsBuilder: (value) {
          final matches = widget.customers
              .where((c) => customerMatches(c, value.text))
              .take(30)
              .toList();
          return [...matches, if (widget.credit != null) _newOption(value.text)];
        },
        onSelected: _picked,
        fieldViewBuilder: (context, controller, focusNode, onSubmit) =>
            SizedBox(
              height: 46,
              child: TextField(
                key: const Key('customer_search_field'),
                controller: controller,
                focusNode: focusNode,
                autofocus: selected != null,
                onSubmitted: (_) => onSubmit(),
                style: TextStyle(
                  color: AppDesign.textStrong,
                  fontSize: 13.5,
                  fontFamily: AppDesign.fontBody,
                ),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: widget.hint,
                  hintStyle: TextStyle(
                    color: AppDesign.textMuted,
                    fontSize: 13.5,
                    fontFamily: AppDesign.fontBody,
                  ),
                  prefixIcon: Icon(
                    CupertinoIcons.person,
                    size: 16,
                    color: AppDesign.textMuted,
                  ),
                  suffixIcon: selected == null
                      ? null
                      : IconButton(
                          tooltip: 'Keep ${selected.name}',
                          icon: Icon(
                            CupertinoIcons.xmark,
                            size: 14,
                            color: AppDesign.textMuted,
                          ),
                          onPressed: () => setState(() => _editing = false),
                        ),
                  filled: true,
                  fillColor: AppDesign.fieldFill,
                  contentPadding: const EdgeInsets.symmetric(vertical: 12),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
                    borderSide: BorderSide(color: AppDesign.fieldBorder),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
                    borderSide: BorderSide(color: AppDesign.blue, width: 1.5),
                  ),
                ),
              ),
            ),
        optionsViewBuilder: (context, onSelected, options) => Align(
          alignment: Alignment.topLeft,
          child: Material(
            color: AppDesign.card,
            elevation: 8,
            borderRadius: BorderRadius.circular(12),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: 300,
                maxWidth: constraints.maxWidth,
              ),
              child: ListView(
                padding: const EdgeInsets.symmetric(vertical: 4),
                shrinkWrap: true,
                children: [
                  for (final c in options)
                    Builder(
                      builder: (context) {
                        final disabled = c.id.isNotEmpty &&
                            widget.disabledReasons.containsKey(c.id);
                        return InkWell(
                          onTap: disabled ? null : () => onSelected(c),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            child: c.id.isEmpty
                                ? Row(
                                    children: [
                                      Icon(
                                        CupertinoIcons.person_badge_plus,
                                        size: 16,
                                        color: AppDesign.primary,
                                      ),
                                      const SizedBox(width: 10),
                                      Text(
                                        '+ New customer',
                                        style: TextStyle(
                                          color: AppDesign.primary,
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                          fontFamily: AppDesign.fontBody,
                                        ),
                                      ),
                                    ],
                                  )
                                : Row(
                                    children: [
                                      _Avatar(name: c.name, size: 28),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              c.name,
                                              softWrap: true,
                                              style: TextStyle(
                                                color: disabled
                                                    ? AppDesign.textMuted
                                                    : AppDesign.textStrong,
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w600,
                                                fontFamily: AppDesign.fontBody,
                                              ),
                                            ),
                                            if (disabled)
                                              Text(
                                                'Already in ${widget.disabledReasons[c.id]}',
                                                style: TextStyle(
                                                  color: AppDesign.textMuted,
                                                  fontSize: 11.5,
                                                  fontFamily: AppDesign.fontBody,
                                                ),
                                              )
                                            else if (customerSubline(c)
                                                .isNotEmpty)
                                              Text(
                                                customerSubline(c),
                                                style: TextStyle(
                                                  color: AppDesign.textMuted,
                                                  fontSize: 11.5,
                                                  fontFamily: AppDesign.fontBody,
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                          ),
                        );
                      },
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Avatar extends StatelessWidget {
  final String name;
  final double size;

  const _Avatar({required this.name, this.size = 30});

  @override
  Widget build(BuildContext context) {
    final initial = name.trim().isEmpty ? '?' : name.trim().characters.first.toUpperCase();
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: AppDesign.headerTint,
        shape: BoxShape.circle,
        border: Border.all(color: AppDesign.cardBorder),
      ),
      child: Text(
        initial,
        style: TextStyle(
          color: AppDesign.textStrong,
          fontSize: size * 0.42,
          fontWeight: FontWeight.w700,
          fontFamily: AppDesign.fontBody,
        ),
      ),
    );
  }
}

/// "+ New customer" dialog: name (required) and phone, saved through
/// [CreditRepository.saveCustomer]. Returns the saved row (with its
/// customer number when the repository assigns one) or null when cancelled
/// or the save failed (the ✗ card already showed the reason).
Future<PosCustomer?> createPosCustomer(
  BuildContext context,
  CreditRepository credit, {
  String name = '',
}) async {
  final nameField = TextEditingController(text: name);
  final phone = TextEditingController();
  final ok = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setLocal) => AlertDialog(
        scrollable: true,
        backgroundColor: AppDesign.card,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        ),
        title: Text(
          'New customer',
          style: TextStyle(
            color: AppDesign.textStrong,
            fontSize: 17,
            fontWeight: FontWeight.w700,
            fontFamily: AppDesign.fontBody,
          ),
        ),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const KitLabel('Name'),
              KitTextField(
                controller: nameField,
                autofocus: true,
                onChanged: (_) => setLocal(() {}),
              ),
              const SizedBox(height: 12),
              const KitLabel('Phone (optional)'),
              KitTextField(controller: phone),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppDesign.primary),
            onPressed: nameField.text.trim().isEmpty
                ? null
                : () => Navigator.of(dialogContext).pop(true),
            child: const Text('Save customer'),
          ),
        ],
      ),
    ),
  );
  final nameText = nameField.text.trim();
  final phoneText = phone.text.trim();
  if (ok != true || !context.mounted) return null;
  final id = const Uuid().v4();
  return runAction<PosCustomer?>(
    context,
    action: () async {
      await credit.saveCustomer(
        PosCustomer(
          id: id,
          name: nameText,
          phone: phoneText.isEmpty ? null : phoneText,
          createdAt: DateTime.now(),
        ),
      );
      final customers = await credit.listCustomers();
      for (final c in customers) {
        if (c.id == id) return c;
      }
      return PosCustomer(
        id: id,
        name: nameText,
        phone: phoneText.isEmpty ? null : phoneText,
        createdAt: DateTime.now(),
      );
    },
    successTitle: 'Customer saved',
    successDetail: (c) => c?.name ?? nameText,
    failTitle: 'Customer not saved',
  );
}
