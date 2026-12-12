import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/theme/app_design.dart';
import '../purchasing/purchasing_common.dart';

/// Credit — the receivables desk. Lists every credit customer with their
/// outstanding balance (loan tenders on completed sales minus recorded
/// repayments), collects repayments split Cash/Bank, and manages the
/// customer directory. Balances are always derived by [CreditRepository];
/// nothing here stores a running total.
class CreditScreen extends StatefulWidget {
  final CreditRepository creditRepository;

  /// Optional: attributes cash repayments to the open drawer. Null simply
  /// records the repayment without a shift link.
  final ShiftRepository? shiftRepository;
  final User currentUser;
  final VoidCallback? onDataChanged;

  const CreditScreen({
    super.key,
    required this.creditRepository,
    this.shiftRepository,
    required this.currentUser,
    this.onDataChanged,
  });

  @override
  State<CreditScreen> createState() => _CreditScreenState();
}

class _CreditScreenState extends State<CreditScreen> {
  static const _uuid = Uuid();

  List<CustomerCredit> _credits = const [];
  List<CreditRepayment> _repayments = const [];
  bool _loading = true;
  String? _error;
  CustomerCredit? _selected;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final results = await Future.wait([
        widget.creditRepository.listCustomerCredits(),
        widget.creditRepository.listRepayments(),
      ]);
      if (!mounted) return;
      setState(() {
        _credits = results[0] as List<CustomerCredit>;
        _repayments = results[1] as List<CreditRepayment>;
        _loading = false;
        _error = null;
        // Keep the open detail pointing at the refreshed record.
        final sel = _selected;
        if (sel != null) {
          _selected = _credits
              .where((c) => c.customer.id == sel.customer.id)
              .firstOrNull;
        }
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
    final selected = _selected;
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppBar(
        backgroundColor: AppDesign.bg,
        foregroundColor: AppDesign.textHi,
        title: Text(
          selected == null ? 'Credit' : selected.customer.name,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
        ),
        actions: [
          if (selected != null)
            IconButton(
              icon: const Icon(CupertinoIcons.chevron_left),
              tooltip: 'Back to customers',
              onPressed: () => setState(() => _selected = null),
            ),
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
              : selected == null
                  ? _customerList()
                  : _customerDetail(selected),
    );
  }

  /// Only customers who still owe money belong on the receivables desk.
  /// A fully repaid (or overpaid/voided-away) balance drops off the list;
  /// the repayment rows themselves are append-only and preserved.
  List<CustomerCredit> get _owingCredits => _credits
      .where((c) => c.outstandingMinorUnits > 0)
      .toList();

  // -- Customer list ------------------------------------------------------

  Widget _customerList() {
    final owing = _owingCredits;
    if (owing.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                CupertinoIcons.checkmark_circle,
                size: 44,
                color: AppDesign.success,
              ),
              const SizedBox(height: 12),
              Text(
                'Nobody owes anything.\nCustomers appear here while they '
                'have an unpaid loan — once they finish repaying, they drop '
                'off this list (their history is kept).',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppDesign.textLo, fontSize: 13),
              ),
            ],
          ),
        ),
      );
    }
    return Column(
      children: [
        Container(
          width: double.infinity,
          margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: AppDesign.cardSoft,
            borderRadius: BorderRadius.circular(AppDesign.radiusCard),
            border: Border.all(color: AppDesign.stroke),
          ),
          child: Row(
            children: [
              Text(
                '${owing.length} customer${owing.length == 1 ? '' : 's'} owe '
                '${MoneyUtils.formatBr(owing.fold<int>(
                  0,
                  (sum, c) => sum + c.outstandingMinorUnits,
                ))}.',
                style: TextStyle(color: AppDesign.textLo, fontSize: 12),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            itemCount: owing.length,
            separatorBuilder: (_, _) => const SizedBox(height: 8),
            itemBuilder: (context, i) {
              final credit = owing[i];
              final outstanding = credit.outstandingMinorUnits;
              return InkWell(
                borderRadius: BorderRadius.circular(AppDesign.radiusCard),
                onTap: () => setState(() => _selected = credit),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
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
                              credit.customer.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: AppDesign.textHi,
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (credit.customer.phone != null)
                              Text(
                                credit.customer.phone!,
                                style: TextStyle(
                                  color: AppDesign.textLo,
                                  fontSize: 12,
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        MoneyUtils.formatBr(outstanding),
                        style: TextStyle(
                          color: outstanding > 0
                              ? AppDesign.danger
                              : AppDesign.textLo,
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          fontFeatures: const [
                            FontFeature.tabularFigures(),
                          ],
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
          ),
        ),
      ],
    );
  }

  // -- Customer detail ----------------------------------------------------

  Widget _customerDetail(CustomerCredit credit) {
    final customer = credit.customer;
    final repayments = [
      for (final r in _repayments)
        if (r.customerId == customer.id) r,
    ];
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: [
        _balanceCard(credit),
        const SizedBox(height: 12),
        _repaymentForm(credit),
        const SizedBox(height: 16),
        _sectionLabel('Repayments'),
        if (repayments.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              'No repayments recorded yet.',
              style: TextStyle(color: AppDesign.textLo, fontSize: 13),
            ),
          )
        else
          for (final r in repayments) _repaymentTile(r),
        const SizedBox(height: 20),
        if (widget.currentUser.role == 'OWNER')
          Center(
            child: TextButton.icon(
              onPressed: () => _deleteCustomer(customer),
              icon: Icon(
                CupertinoIcons.trash,
                size: 16,
                color: AppDesign.danger,
              ),
              label: Text(
                'Remove customer',
                style: TextStyle(color: AppDesign.danger, fontSize: 13),
              ),
            ),
          ),
      ],
    );
  }

  Widget _balanceCard(CustomerCredit credit) {
    Widget stat(String label, int value, Color color) {
      return Expanded(
        child: Column(
          children: [
            Text(
              MoneyUtils.formatBr(value),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: color,
                fontSize: 15,
                fontWeight: FontWeight.w700,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              style: TextStyle(color: AppDesign.textLo, fontSize: 11),
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: AppDesign.cardSoft,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: Row(
        children: [
          stat('Outstanding', credit.outstandingMinorUnits, AppDesign.danger),
          stat(
            'Loaned',
            credit.outstandingMinorUnits + _repaidFor(credit),
            AppDesign.textHi,
          ),
          stat('Repaid', _repaidFor(credit), AppDesign.accent),
        ],
      ),
    );
  }

  int _repaidFor(CustomerCredit credit) {
    var sum = 0;
    for (final r in _repayments) {
      if (r.customerId == credit.customer.id) sum += r.totalMinorUnits;
    }
    return sum;
  }

  // -- Repayment form -----------------------------------------------------

  final _cashController = TextEditingController();
  final _bankController = TextEditingController();
  final _noteController = TextEditingController();
  bool _recording = false;

  @override
  void dispose() {
    _cashController.dispose();
    _bankController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  Widget _repaymentForm(CustomerCredit credit) {
    final outstanding = credit.outstandingMinorUnits;
    if (outstanding <= 0) {
      return Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: AppDesign.cardSoft,
          borderRadius: BorderRadius.circular(AppDesign.radiusCard),
          border: Border.all(color: AppDesign.stroke),
        ),
        child: Text(
          'This customer has no outstanding balance.',
          style: TextStyle(color: AppDesign.textLo, fontSize: 13),
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionLabel('Record repayment'),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _cashController,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  style: TextStyle(color: AppDesign.textHi, fontSize: 14),
                  decoration: purchasingInputDecoration('Cash'),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _bankController,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  style: TextStyle(color: AppDesign.textHi, fontSize: 14),
                  decoration: purchasingInputDecoration('Bank'),
                  onChanged: (_) => setState(() {}),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _noteController,
            style: TextStyle(color: AppDesign.textHi, fontSize: 14),
            decoration: purchasingInputDecoration('Note (optional)'),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _recording ? null : () => _recordRepayment(credit),
              child: Text(
                _recording
                    ? 'Recording…'
                    : 'Collect ${MoneyUtils.formatBr(
                        _repaymentTotal(credit),
                      )}',
              ),
            ),
          ),
        ],
      ),
    );
  }

  int _repaymentTotal(CustomerCredit credit) {
    final cash =
        MoneyUtils.stringToMinorUnits(_cashController.text.trim()) ?? 0;
    final bank =
        MoneyUtils.stringToMinorUnits(_bankController.text.trim()) ?? 0;
    final total = cash + bank;
    return total > credit.outstandingMinorUnits
        ? credit.outstandingMinorUnits
        : total;
  }

  Future<void> _recordRepayment(CustomerCredit credit) async {
    final cashText = _cashController.text.trim();
    final bankText = _bankController.text.trim();
    final cash = cashText.isEmpty
        ? 0
        : MoneyUtils.stringToMinorUnits(cashText);
    final bank = bankText.isEmpty
        ? 0
        : MoneyUtils.stringToMinorUnits(bankText);
    if (cash == null || bank == null || cash + bank <= 0) {
      _showMessage('Enter a repayment amount greater than zero.');
      return;
    }
    if (cash + bank > credit.outstandingMinorUnits) {
      _showMessage(
        'Repayment exceeds the outstanding balance of '
        '${MoneyUtils.formatBr(credit.outstandingMinorUnits)}.',
      );
      return;
    }
    setState(() => _recording = true);
    try {
      String? shiftId;
      final shifts = widget.shiftRepository;
      if (shifts != null) {
        final shift = await shifts.getActiveShift(
          userId: widget.currentUser.id,
        );
        shiftId = shift?.id;
      }
      await widget.creditRepository.recordRepayment(
        id: _uuid.v4(),
        customerId: credit.customer.id,
        cashMinorUnits: cash,
        bankMinorUnits: bank,
        note: _noteController.text.trim().isEmpty
            ? null
            : _noteController.text.trim(),
        shiftId: shiftId,
        createdBy: widget.currentUser.id,
        createdAt: DateTime.now(),
      );
      _cashController.clear();
      _bankController.clear();
      _noteController.clear();
      await _load();
      widget.onDataChanged?.call();
    } catch (e) {
      _showMessage('$e');
    } finally {
      if (mounted) setState(() => _recording = false);
    }
  }

  Widget _repaymentTile(CreditRepayment r) {
    final when = r.createdAt;
    final stamp =
        '${when.year}-${when.month.toString().padLeft(2, '0')}-'
        '${when.day.toString().padLeft(2, '0')} '
        '${when.hour.toString().padLeft(2, '0')}:'
        '${when.minute.toString().padLeft(2, '0')}';
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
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
                  [
                    if (r.cashMinorUnits > 0)
                      'Cash ${MoneyUtils.formatBr(r.cashMinorUnits)}',
                    if (r.bankMinorUnits > 0)
                      'Bank ${MoneyUtils.formatBr(r.bankMinorUnits)}',
                  ].join('  ·  '),
                  style: TextStyle(color: AppDesign.textHi, fontSize: 13),
                ),
                Text(
                  [
                    stamp,
                    if (r.note != null) r.note!,
                  ].join('  ·  '),
                  style: TextStyle(color: AppDesign.textLo, fontSize: 11),
                ),
              ],
            ),
          ),
          Text(
            MoneyUtils.formatBr(r.totalMinorUnits),
            style: TextStyle(
              color: AppDesign.accent,
              fontSize: 14,
              fontWeight: FontWeight.w700,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }

  // -- Customer management ------------------------------------------------

  Widget _sectionLabel(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        text,
        style: TextStyle(
          color: AppDesign.textLo,
          fontSize: 12,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.4,
        ),
      ),
    );
  }

  Future<void> _deleteCustomer(PosCustomer customer) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Remove ${customer.name}?'),
        content: const Text(
          'The customer is hidden from the directory. Their sales and '
          'repayments are preserved.',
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
      setState(() => _selected = null);
      await _load();
      widget.onDataChanged?.call();
    } catch (e) {
      _showMessage('$e');
    }
  }
}
