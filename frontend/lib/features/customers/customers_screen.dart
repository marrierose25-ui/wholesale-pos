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
  String _search = '';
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
                child: Text(_error!, style: TextStyle(color: AppDesign.danger)),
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
              Icon(CupertinoIcons.person_2, size: 44, color: AppDesign.textLo),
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
    final query = _search.trim().toLowerCase();
    final sorted =
        [
          for (final c in _customers)
            if (query.isEmpty ||
                c.name.toLowerCase().contains(query) ||
                (c.phone ?? '').toLowerCase().contains(query) ||
                c.matchesNumberQuery(query))
              c,
        ]..sort((a, b) {
          final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
          return byName == 0 ? a.id.compareTo(b.id) : byName;
        });
    const minWidth = 620.0;
    TextStyle headerStyle = TextStyle(
      color: AppDesign.textLo,
      fontSize: 11,
      fontWeight: FontWeight.w700,
    );
    Widget cell(String text, {double? width, TextStyle? style}) => SizedBox(
      width: width,
      child: Text(
        text,
        style: style ?? TextStyle(color: AppDesign.textHi, fontSize: 13),
      ),
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 80),
      scrollDirection: Axis.vertical,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: TextField(
              onChanged: (value) => setState(() => _search = value),
              decoration: purchasingInputDecoration(
                'Search by number, name or phone',
              ),
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: minWidth,
              child: Column(
                children: [
                  Container(
                    color: AppDesign.cardSoft,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        cell('No.', width: 55, style: headerStyle),
                        cell('Name and phone', width: 270, style: headerStyle),
                        cell('Date added', width: 150, style: headerStyle),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: Text('Owes', style: headerStyle),
                          ),
                        ),
                      ],
                    ),
                  ),
                  for (var i = 0; i < sorted.length; i++)
                    InkWell(
                      onTap: () => _editCustomer(sorted[i]),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: i.isEven ? AppDesign.card : AppDesign.bg,
                          border: Border(
                            bottom: BorderSide(color: AppDesign.stroke),
                          ),
                        ),
                        child: Row(
                          children: [
                            cell(sorted[i].numberLabel, width: 55),
                            SizedBox(
                              width: 270,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    sorted[i].name,
                                    style: TextStyle(
                                      color: AppDesign.primary,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  if (sorted[i].phone != null)
                                    Text(
                                      sorted[i].phone!,
                                      style: TextStyle(
                                        color: AppDesign.textHi,
                                        fontSize: 12,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            cell(
                              '${sorted[i].createdAt.day.toString().padLeft(2, '0')}/${sorted[i].createdAt.month.toString().padLeft(2, '0')}/${sorted[i].createdAt.year}',
                              width: 150,
                            ),
                            Expanded(
                              child: Align(
                                alignment: Alignment.centerRight,
                                child: (_outstanding[sorted[i].id] ?? 0) > 0
                                    ? Text(
                                        MoneyUtils.formatBr(
                                          _outstanding[sorted[i].id]!,
                                        ),
                                        style: TextStyle(
                                          color: AppDesign.danger,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      )
                                    : const SizedBox.shrink(),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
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
              child: Text('Remove', style: TextStyle(color: AppDesign.danger)),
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
    final duplicate = phone.isEmpty
        ? null
        : _customers.where((c) => c.id != existing?.id && c.phone == phone);
    final warning = duplicate == null || duplicate.isEmpty
        ? null
        : 'Phone already belongs to customer '
              '${duplicate.first.numberLabel} (${duplicate.first.name}).';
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
      if (warning != null) _showMessage(warning);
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
