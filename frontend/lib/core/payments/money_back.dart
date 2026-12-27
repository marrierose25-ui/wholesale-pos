import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../theme/app_design.dart';
import '../theme/ui_kit/ui_kit.dart';
import 'bank_picker.dart';

/// How money goes back to the customer in one refund window: cash, bank or
/// part of each. A window can offer LOAN (off the loan) and REST (no money
/// back) too.
class MoneyBackChoice {
  String method;

  /// The cash part when [method] is BOTH.
  final TextEditingController cash;
  final BankChoice bank;

  MoneyBackChoice({this.method = 'CASH', int cashMinor = 0, String? bankName})
    : cash = TextEditingController(
        text: cashMinor == 0 ? '' : MoneyUtils.minorUnitsToString(cashMinor),
      ),
      bank = BankChoice(name: bankName);

  int? get _cashMinor => MoneyUtils.stringToMinorUnits(cash.text.trim());

  /// False while something of [total] is still open: which bank, or how much
  /// of it is cash.
  bool ready(int total) => switch (method) {
    'BANK' => !bank.missing,
    'BOTH' =>
      !bank.missing && (_cashMinor ?? 0) > 0 && _cashMinor! < total,
    _ => true,
  };

  RefundWay get way => RefundWay(
    method,
    cashMinor: method == 'BOTH' ? _cashMinor ?? 0 : 0,
    bankName: method == 'BANK' || method == 'BOTH' ? bank.name : null,
  );
}

/// The choices of [choice] as a list, with the amounts and the bank where they
/// are needed.
class MoneyBackPicker extends StatelessWidget {
  final MoneyBackChoice choice;
  final int total;
  final VoidCallback onChanged;

  /// Shown when the sale has a loan; [loanFits] is false when the loan is
  /// smaller than the refund.
  final int loanMinor;
  final bool loanFits;

  /// Offers "No money back".
  final bool allowRest;

  /// Under the choices, such as what a cash refund means for a loan.
  final String? note;

  const MoneyBackPicker({
    super.key,
    required this.choice,
    required this.total,
    required this.onChanged,
    this.loanMinor = 0,
    this.loanFits = false,
    this.allowRest = false,
    this.note,
  });

  Widget _way(String value, String label, String sub, {bool enabled = true}) =>
      _RefundWayRow(
        value: value,
        selected: choice.method == value,
        label: label,
        sub: sub,
        onTap: enabled
            ? () {
                choice.method = value;
                onChanged();
              }
            : null,
      );

  @override
  Widget build(BuildContext context) {
    final both = choice.method == 'BOTH';
    final cash = choice._cashMinor ?? 0;
    final small = AppDesign.body(color: AppDesign.textMuted, fontSize: 12.5);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const KitLabel('How does the money go back?'),
        _way('CASH', 'Cash', 'Comes out of the Register today'),
        _way('BANK', 'Bank', 'Only written down, the Register stays the same'),
        _way('BOTH', 'Cash and bank', 'Part in cash, the rest by bank'),
        if (both) ...[
          const KitLabel('How much in cash?'),
          KitTextField(
            fieldKey: const Key('refund_cash_part'),
            controller: choice.cash,
            hint: '0',
            numeric: true,
            onChanged: (_) => onChanged(),
          ),
          const SizedBox(height: 6),
          Text(
            cash > 0 && cash < total
                ? 'By bank: ${formatMoney(total - cash)}'
                : 'More than 0 and less than ${formatMoney(total)}',
            key: const Key('refund_bank_part'),
            style: small,
          ),
          const SizedBox(height: 6),
        ],
        if (both || choice.method == 'BANK')
          BankPicker(choice: choice.bank, onChanged: onChanged),
        if (loanMinor > 0)
          _way(
            'LOAN',
            'Off the loan',
            'This sale has a loan of ${formatMoney(loanMinor)}. '
                'No money goes back.',
            enabled: loanFits,
          ),
        if (allowRest)
          _way(
            'REST',
            'No money back',
            'When the customer has not paid for them yet',
          ),
        if (note != null) ...[
          const SizedBox(height: 6),
          Text(note!, style: small),
        ],
      ],
    );
  }
}

/// Asks how [total] goes back. Null when the person goes back instead.
Future<RefundWay?> askMoneyBack(
  BuildContext context, {
  required String title,
  required String message,
  required int total,
  String confirmLabel = 'Refund',
  bool allowRest = false,
  MoneyBackChoice? start,
}) {
  final choice = start ?? MoneyBackChoice();
  return showDialog<RefundWay>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) => KitDialog(
        title: title,
        body: [
          Text(
            message,
            style: TextStyle(
              color: AppDesign.textSecondary,
              fontSize: 13.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
          const SizedBox(height: 8),
          SummaryRow(
            'Money back',
            formatMoney(choice.method == 'REST' ? 0 : total),
            bold: true,
          ),
          const SizedBox(height: 6),
          MoneyBackPicker(
            choice: choice,
            total: total,
            allowRest: allowRest,
            onChanged: () => setLocal(() {}),
          ),
        ],
        actions: [
          BusyButton(
            label: 'Back',
            style: BusyButtonStyle.outline,
            onPressed: () async => Navigator.of(ctx).pop(),
          ),
          BusyButton(
            key: const Key('money_back_confirm'),
            label: confirmLabel,
            onPressed: choice.ready(total)
                ? () async => Navigator.of(ctx).pop(choice.way)
                : null,
          ),
        ],
      ),
    ),
  );
}

/// "cash 1,000 · bank 500 (CBE)" for money that went back.
String moneyBackText(int cash, int bank, String? bankName) => [
  if (cash > 0) 'cash ${formatMoney(cash)}',
  if (bank > 0)
    'bank ${formatMoney(bank)}'
        '${bankName == null || bankName.isEmpty ? '' : ' ($bankName)'}',
].join(' · ');

/// One way to give money back; grey when [onTap] is null.
class _RefundWayRow extends StatelessWidget {
  final String value;
  final bool selected;
  final String label;
  final String sub;
  final VoidCallback? onTap;

  const _RefundWayRow({
    required this.value,
    required this.selected,
    required this.label,
    required this.sub,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) => Opacity(
    opacity: onTap == null ? 0.45 : 1,
    child: InkWell(
      key: ValueKey('pickup_refund_$value'),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(
                selected
                    ? CupertinoIcons.checkmark_circle_fill
                    : CupertinoIcons.circle,
                size: 22,
                color: selected ? AppDesign.primary : AppDesign.textMuted,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      color: AppDesign.textStrong,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    sub,
                    style: AppDesign.body(
                      color: AppDesign.textMuted,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
