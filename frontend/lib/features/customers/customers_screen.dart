import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/theme/app_design.dart';
import '../purchasing/purchasing_common.dart';

/// Customers — the POS customer directory. Every sale is booked against a
/// record from this list (the checkout picker reads the same repository),
/// so names, phones and notes are maintained here once instead of being
/// re-typed at the till. Outstanding balances come from [CreditRepository]
/// so the directory and the Credit desk can never disagree.
class CustomersScreen extends StatefulWidget {
  final CreditRepository creditRepository;
  final User currentUser;
  final VoidCallback? onDataChanged;

  const CustomersScreen({
    super.key,
    required this.creditRepository,
    required this.currentUser,
    this.onDataChanged,
  });

  @override
  State<CustomersScreen> createState() => _CustomersScreenState();
}

class _CustomersScreenState extends State<CustomersScreen> {
  static const _uuid = Uuid();

  List<PosCustomer> _customers = const [];
  Map<String, int> _outstanding = const {};
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final results = await Future.wait([
        widget.creditRepository.listCustomers(),
        widget.creditRepository.listCustomerCredits(),
      ]);
      if (!mounted) return;
      final credits = results[1] as List<CustomerCredit>;
      setState(() {
        _customers = results[0] as List<PosCustomer>;
        _outstanding = {
          for (final c in credits) c.customer.id: c.outstandingMinorUnits,
        };
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppBar(
        backgroundColor: AppDesign.bg,
        foregroundColor: AppDesign.textHi,
        title: const Text(
          'Customers',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
        ),
        actions: [
          IconButton(
            icon: const Icon(CupertinoIcons.refresh),
            tooltip: 'Refresh',
            onPressed: _load,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      _error!,
                      style: TextStyle(color: AppDesign.danger),
                    ),
                  ),
                )
              : _customerList(),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _editCustomer,
        icon: const Icon(CupertinoIcons.person_badge_plus),
        label: const Text('Customer'),
        // The theme forces CircleBorder for small FABs; extended FABs need
        // the stadium shape or the label is clipped into a green circle.
        shape: const StadiumBorder(),
      ),
    );
  }

  Widget _customerList() {
    if (_customers.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                CupertinoIcons.person_2,
                size: 44,
                color: AppDesign.textLo,
              ),
              const SizedBox(height: 12),
              Text(
                'No customers yet. Add the people who buy from you — the '
                'POS checkout picks from this list.',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppDesign.textLo, fontSize: 13),
              ),
            ],
          ),
        ),
      );
    }
    final sorted = [..._customers]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 80),
      itemCount: sorted.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, i) {
        final customer = sorted[i];
        final outstanding = _outstanding[customer.id] ?? 0;
        return InkWell(
          borderRadius: BorderRadius.circular(AppDesign.radiusCard),
          onTap: () => _editCustomer(customer),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: AppDesign.card,
              borderRadius: BorderRadius.circular(AppDesign.radiusCard),
              border: Border.all(color: AppDesign.stroke),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        customer.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppDesign.textHi,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        [
                          if (customer.phone != null) customer.phone!,
                          if (customer.notes != null &&
                              customer.notes!.isNotEmpty)
                            customer.notes!,
                        ].join('  ·  '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppDesign.textLo,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                if (outstanding > 0)
                  Text(
                    MoneyUtils.formatBr(outstanding),
                    style: TextStyle(
                      color: AppDesign.danger,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                const SizedBox(width: 4),
                Icon(
                  CupertinoIcons.chevron_right,
                  size: 16,
                  color: AppDesign.textLo,
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Add or edit a customer. [existing] null opens the create dialog.
  Future<void> _editCustomer([PosCustomer? existing]) async {
    final nameController = TextEditingController(text: existing?.name ?? '');
    final phoneController = TextEditingController(text: existing?.phone ?? '');
    final notesController = TextEditingController(text: existing?.notes ?? '');
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(existing == null ? 'New customer' : 'Edit customer'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameController,
              autofocus: existing == null,
              decoration: purchasingInputDecoration('Name'),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: phoneController,
              decoration: purchasingInputDecoration('Phone (optional)'),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: notesController,
              decoration: purchasingInputDecoration('Notes (optional)'),
            ),
          ],
        ),
        actions: [
          if (existing != null && widget.currentUser.role == 'OWNER')
            TextButton(
              onPressed: () {
                Navigator.of(dialogContext).pop(false);
                _deleteCustomer(existing);
              },
              child: Text(
                'Remove',
                style: TextStyle(color: AppDesign.danger),
              ),
            ),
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
    final notes = notesController.text.trim();
    nameController.dispose();
    phoneController.dispose();
    notesController.dispose();
    if (saved != true || !mounted) return;
    if (name.isEmpty) {
      _showMessage('A customer needs a name.');
      return;
    }
    try {
      await widget.creditRepository.saveCustomer(
        PosCustomer(
          id: existing?.id ?? _uuid.v4(),
          name: name,
          phone: phone.isEmpty ? null : phone,
          notes: notes.isEmpty ? null : notes,
          createdAt: existing?.createdAt ?? DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      );
      await _load();
      widget.onDataChanged?.call();
    } catch (e) {
      _showMessage('$e');
    }
  }

  Future<void> _deleteCustomer(PosCustomer customer) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Remove ${customer.name}?'),
        content: const Text(
          'The customer is hidden from the directory and the POS picker. '
          'Their sales and repayments are preserved.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await widget.creditRepository.deleteCustomer(
        customer.id,
        actorUserId: widget.currentUser.id,
      );
      await _load();
      widget.onDataChanged?.call();
    } catch (e) {
      _showMessage('$e');
    }
  }
}
