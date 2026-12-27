import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/salesman.dart';

import '../../core/feedback/feedback.dart';
import '../../core/payments/bank_picker.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';

int _money(TextEditingController c) =>
    MoneyUtils.stringToMinorUnits(c.text.trim()) ?? 0;
int _milli(TextEditingController c) =>
    MoneyUtils.stringToMilliunits(c.text.trim()) ?? 0;

/// Money typed in a field, or null while it is empty or not a number.
int? _moneyOrNull(TextEditingController c) =>
    MoneyUtils.stringToMinorUnits(c.text.trim());

String _plain(int? minor) => minor == null || minor == 0
    ? ''
    : MoneyUtils.minorUnitsToString(minor).replaceFirst(RegExp(r'\.00$'), '');

Future<bool> _show(BuildContext context, Widget dialog) async =>
    await showDialog<bool>(context: context, builder: (_) => dialog) == true;

/// New load, or edit of [item]. Owner only.
Future<bool> showSalesmanItemDialog(
  BuildContext context, {
  required SalesmanRepository repository,
  required SalesmanBook book,
  required String userId,
  SalesmanItem? item,
}) => _show(
  context,
  _ItemDialog(repository: repository, book: book, userId: userId, item: item),
);

/// New sale on [item], or edit of [sale].
Future<bool> showSalesmanSaleDialog(
  BuildContext context, {
  required SalesmanRepository repository,
  required SalesmanBook book,
  required String userId,
  required SalesmanItem item,
  SalesmanSale? sale,
}) => _show(
  context,
  _SaleDialog(
    repository: repository,
    book: book,
    userId: userId,
    item: item,
    sale: sale,
  ),
);

Future<bool> showSalesmanAdjustDialog(
  BuildContext context, {
  required SalesmanRepository repository,
  required SalesmanItem item,
  required int leftMilliunits,
  required String userId,
}) => _show(
  context,
  _AdjustDialog(
    repository: repository,
    item: item,
    left: leftMilliunits,
    userId: userId,
  ),
);

Future<bool> showSalesmanPayDialog(
  BuildContext context, {
  required SalesmanRepository repository,
  required SalesmanSale sale,
  required String userId,
}) => _show(
  context,
  _PayDialog(repository: repository, sale: sale, userId: userId),
);

Widget _gap() => const SizedBox(height: 12);

Widget _pair(Widget a, Widget b) => Row(
  crossAxisAlignment: CrossAxisAlignment.start,
  children: [
    Expanded(child: a),
    const SizedBox(width: 10),
    Expanded(child: b),
  ],
);

Widget _labelled(String label, Widget field) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [KitLabel(label), field],
);

Widget _hint(String text, {Color? color}) => Padding(
  padding: const EdgeInsets.only(top: 6),
  child: Text(
    text,
    style: TextStyle(
      color: color ?? AppDesign.textMuted,
      fontSize: 12.5,
      fontFamily: AppDesign.fontBody,
    ),
  ),
);

List<Widget> _buttons(
  BuildContext context, {
  required String label,
  required Future<void> Function()? onSave,
}) => [
  BusyButton(
    label: 'Close',
    style: BusyButtonStyle.outline,
    onPressed: () async => Navigator.of(context).pop(false),
  ),
  BusyButton(
    key: const ValueKey('salesman_dialog_save'),
    label: label,
    onPressed: onSave,
  ),
];

class _ItemDialog extends StatefulWidget {
  final SalesmanRepository repository;
  final SalesmanBook book;
  final String userId;
  final SalesmanItem? item;

  const _ItemDialog({
    required this.repository,
    required this.book,
    required this.userId,
    this.item,
  });

  @override
  State<_ItemDialog> createState() => _ItemDialogState();
}

class _ItemDialogState extends State<_ItemDialog> {
  late final SalesmanItem? _old = widget.item;
  late final _name = TextEditingController(text: _old?.name);
  late final _unit = TextEditingController(text: _old?.unit ?? 'carton');
  late final _bought = TextEditingController(
    text: _plain(widget.book.costs[_old?.id]),
  );
  late final _selling = TextEditingController(
    text: _plain(_old?.sellingPriceMinorUnits),
  );
  late final _qty = TextEditingController(
    text: _old == null
        ? ''
        : MoneyUtils.milliunitsToString(_old.quantityMilliunits),
  );

  @override
  void dispose() {
    for (final c in [_name, _unit, _bought, _selling, _qty]) {
      c.dispose();
    }
    super.dispose();
  }

  /// "Sosi 2" when "Sosi" is already there.
  String? get _savedAs {
    if (_old != null || _name.text.trim().isEmpty) return null;
    final (base, no) = SalesmanMath.nextBatch(_name.text, [
      for (final i in widget.book.items)
        {'base_name': i.baseName, 'batch_no': i.batchNo, 'name': i.name},
    ]);
    return no > 1 ? SalesmanMath.label(base, no) : null;
  }

  /// A new load needs its bought price. In an edit an empty box means "leave
  /// it alone", because this device may not have received it yet.
  bool get _ready =>
      _name.text.trim().isNotEmpty &&
      _unit.text.trim().isNotEmpty &&
      (_moneyOrNull(_bought) != null ||
          (_old != null && _bought.text.trim().isEmpty)) &&
      _moneyOrNull(_selling) != null &&
      _milli(_qty) > 0;

  Future<void> _save() async {
    final navigator = Navigator.of(context);
    final id = await runAction<String>(
      context,
      action: () => widget.repository.saveItem(
        id: _old?.id,
        name: _name.text.trim(),
        unit: _unit.text.trim(),
        boughtPriceMinorUnits: _moneyOrNull(_bought),
        sellingPriceMinorUnits: _money(_selling),
        quantityMilliunits: _milli(_qty),
        userId: widget.userId,
      ),
      successTitle: 'Item saved',
      successDetail: (_) => _savedAs ?? _name.text.trim(),
      failTitle: 'Item not saved',
    );
    if (id != null) navigator.pop(true);
  }

  @override
  Widget build(BuildContext context) {
    void changed(String _) => setState(() {});
    final hasSales = _old != null && widget.book.salesOf(_old.id).isNotEmpty;
    return KitDialog(
      title: _old == null ? 'New item' : 'Edit item',
      body: [
        _labelled(
          'Name',
          KitTextField(
            fieldKey: const ValueKey('salesman_name'),
            controller: _name,
            hint: 'Sosi',
            onChanged: changed,
          ),
        ),
        if (_savedAs != null) _hint('Saved as $_savedAs'),
        _gap(),
        _pair(
          _labelled(
            'Unit',
            KitTextField(
              fieldKey: const ValueKey('salesman_unit'),
              controller: _unit,
              enabled: !hasSales,
              onChanged: changed,
            ),
          ),
          _labelled(
            'Quantity that came',
            KitTextField(
              fieldKey: const ValueKey('salesman_qty'),
              controller: _qty,
              numeric: true,
              hint: '0',
              onChanged: changed,
            ),
          ),
        ),
        _gap(),
        _pair(
          _labelled(
            'Bought price',
            KitTextField(
              fieldKey: const ValueKey('salesman_bought'),
              controller: _bought,
              numeric: true,
              hint: '0',
              onChanged: changed,
            ),
          ),
          _labelled(
            'Selling price',
            KitTextField(
              fieldKey: const ValueKey('salesman_selling'),
              controller: _selling,
              numeric: true,
              hint: '0',
              onChanged: changed,
            ),
          ),
        ),
        _hint('The bought price includes every cost of this load.'),
      ],
      actions: _buttons(
        context,
        label: 'Save item',
        onSave: _ready ? _save : null,
      ),
    );
  }
}

class _SaleDialog extends StatefulWidget {
  final SalesmanRepository repository;
  final SalesmanBook book;
  final String userId;
  final SalesmanItem item;
  final SalesmanSale? sale;

  const _SaleDialog({
    required this.repository,
    required this.book,
    required this.userId,
    required this.item,
    this.sale,
  });

  @override
  State<_SaleDialog> createState() => _SaleDialogState();
}

class _SaleDialogState extends State<_SaleDialog> {
  late final _customer = TextEditingController(text: widget.sale?.customerName);
  late final _qty = TextEditingController(
    text: widget.sale == null
        ? ''
        : MoneyUtils.milliunitsToString(widget.sale!.quantityMilliunits),
  );
  late final _price = TextEditingController(
    text: _plain(
      widget.sale?.unitPriceMinorUnits ?? widget.item.sellingPriceMinorUnits,
    ),
  );

  /// An edit gives its own old quantity back first.
  late final int _left =
      widget.book.leftOf(widget.item) + (widget.sale?.quantityMilliunits ?? 0);

  @override
  void dispose() {
    _customer.dispose();
    _qty.dispose();
    _price.dispose();
    super.dispose();
  }

  int get _total => SalesmanMath.amount(_milli(_qty), _money(_price));
  int get _paid => widget.sale?.paid ?? 0;

  String? get _problem {
    if (_milli(_qty) > _left) {
      return 'Only ${formatQty(_left, widget.item.unit)} left.';
    }
    if (_milli(_qty) > 0 && _total < _paid) {
      return 'Already paid ${formatMoney(_paid)}.';
    }
    return null;
  }

  Future<void> _save() async {
    final navigator = Navigator.of(context);
    final id = await runAction<String>(
      context,
      action: () => widget.repository.saveSale(
        saleId: widget.sale?.id,
        itemId: widget.item.id,
        customerName: _customer.text.trim(),
        quantityMilliunits: _milli(_qty),
        unitPriceMinorUnits: _money(_price),
        userId: widget.userId,
      ),
      successTitle: 'Sale saved',
      successDetail: (_) =>
          '${_customer.text.trim()} · '
          '${formatQty(_milli(_qty), widget.item.unit)}',
      failTitle: 'Sale not saved',
    );
    if (id != null) navigator.pop(true);
  }

  @override
  Widget build(BuildContext context) {
    void changed(String _) => setState(() {});
    final typed = _customer.text.trim();
    final query = typed.toLowerCase();
    final known = widget.book.customers.any(
      (c) => c.name.toLowerCase() == query,
    );
    final matches = known
        ? const <SalesmanCustomer>[]
        : widget.book.customers
              .where((c) => c.name.toLowerCase().contains(query))
              .take(5)
              .toList();
    final cost = widget.book.costs[widget.item.id];
    final below = cost != null && (_moneyOrNull(_price) ?? cost) < cost;
    final problem = _problem;
    return KitDialog(
      title: widget.sale == null ? 'Add customer' : 'Edit sale',
      badge: StatusChip(widget.item.name, tone: StatusTone.green),
      body: [
        _labelled(
          'Customer',
          KitTextField(
            fieldKey: const ValueKey('salesman_customer'),
            controller: _customer,
            hint: 'Type a name',
            onChanged: changed,
          ),
        ),
        if (matches.isNotEmpty || (typed.isNotEmpty && !known))
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final c in matches)
                  TopBarPill(
                    label: c.name,
                    onTap: () => setState(() => _customer.text = c.name),
                  ),
                if (typed.isNotEmpty && !known) _hint('Add $typed'),
              ],
            ),
          ),
        _gap(),
        _pair(
          _labelled(
            'Quantity (${widget.item.unit})',
            KitTextField(
              fieldKey: const ValueKey('salesman_sale_qty'),
              controller: _qty,
              numeric: true,
              hint: '0',
              onChanged: changed,
            ),
          ),
          _labelled(
            'Unit price',
            KitTextField(
              fieldKey: const ValueKey('salesman_sale_price'),
              controller: _price,
              numeric: true,
              hint: '0',
              onChanged: changed,
            ),
          ),
        ),
        _hint(
          problem ?? '${formatQty(_left, widget.item.unit)} left',
          color: problem == null ? null : AppDesign.amountRed,
        ),
        if (below) _hint('Below the bought price', color: AppDesign.amountRed),
        const KitDivider(),
        SummaryRow('Total', formatMoney(_total), big: true),
      ],
      actions: _buttons(
        context,
        label: 'Save sale',
        onSave:
            typed.isNotEmpty &&
                _milli(_qty) > 0 &&
                _moneyOrNull(_price) != null &&
                problem == null
            ? _save
            : null,
      ),
    );
  }
}

class _AdjustDialog extends StatefulWidget {
  final SalesmanRepository repository;
  final SalesmanItem item;
  final int left;
  final String userId;

  const _AdjustDialog({
    required this.repository,
    required this.item,
    required this.left,
    required this.userId,
  });

  @override
  State<_AdjustDialog> createState() => _AdjustDialogState();
}

class _AdjustDialogState extends State<_AdjustDialog> {
  final _qty = TextEditingController();
  final _reason = TextEditingController();
  int _side = 0;

  @override
  void dispose() {
    _qty.dispose();
    _reason.dispose();
    super.dispose();
  }

  int get _delta => _side == 0 ? _milli(_qty) : -_milli(_qty);
  int get _after => widget.left + _delta;

  Future<void> _save() async {
    final navigator = Navigator.of(context);
    final done = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.adjustItem(
          itemId: widget.item.id,
          deltaMilliunits: _delta,
          reason: _reason.text.trim(),
          userId: widget.userId,
        );
        return true;
      },
      successTitle: 'Adjustment saved',
      successDetail: (_) => '${formatQty(_after, widget.item.unit)} left',
      failTitle: 'Adjustment not saved',
    );
    if (done == true) navigator.pop(true);
  }

  @override
  Widget build(BuildContext context) {
    void changed(String _) => setState(() {});
    final short = _side == 1 && _after < 0;
    return KitDialog(
      title: 'Adjustment',
      badge: StatusChip(widget.item.name, tone: StatusTone.green),
      body: [
        Align(
          alignment: Alignment.centerLeft,
          child: AppSegmented(
            tabs: const ['Add', 'Take off'],
            selectedIndex: _side,
            onSelect: (i) => setState(() => _side = i),
          ),
        ),
        _gap(),
        _labelled(
          'Quantity (${widget.item.unit})',
          KitTextField(
            fieldKey: const ValueKey('salesman_adjust_qty'),
            controller: _qty,
            numeric: true,
            hint: '0',
            onChanged: changed,
          ),
        ),
        _gap(),
        _labelled(
          'Reason',
          KitTextField(
            fieldKey: const ValueKey('salesman_adjust_reason'),
            controller: _reason,
            hint: 'Damaged',
            onChanged: changed,
          ),
        ),
        const KitDivider(),
        SummaryRow(
          'Left after',
          formatQty(_after, widget.item.unit),
          tone: short ? SummaryTone.red : SummaryTone.normal,
          bold: true,
        ),
      ],
      actions: _buttons(
        context,
        label: 'Save adjustment',
        onSave: _delta != 0 && !short && _reason.text.trim().isNotEmpty
            ? _save
            : null,
      ),
    );
  }
}

class _PayDialog extends StatefulWidget {
  final SalesmanRepository repository;
  final SalesmanSale sale;
  final String userId;

  const _PayDialog({
    required this.repository,
    required this.sale,
    required this.userId,
  });

  @override
  State<_PayDialog> createState() => _PayDialogState();
}

class _PayDialogState extends State<_PayDialog> {
  final _cash = TextEditingController();
  final _bank = TextEditingController();
  final _bankChoice = BankChoice();

  @override
  void dispose() {
    _cash.dispose();
    _bank.dispose();
    _bankChoice.dispose();
    super.dispose();
  }

  int get _paying => _money(_cash) + _money(_bank);
  int get _after => widget.sale.remaining - _paying;

  Future<void> _save() async {
    final navigator = Navigator.of(context);
    final done = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.pay(
          widget.sale.id,
          cashMinor: _money(_cash),
          bankMinor: _money(_bank),
          bankName: _bankChoice.name,
          userId: widget.userId,
        );
        return true;
      },
      successTitle: 'Payment saved',
      successDetail: (_) =>
          _after == 0 ? 'Paid' : '${formatMoney(_after)} remaining',
      failTitle: 'Payment not saved',
    );
    if (done == true) navigator.pop(true);
  }

  @override
  Widget build(BuildContext context) {
    void changed(String _) => setState(() {});
    return KitDialog(
      title: 'Mark as paid',
      badge: StatusChip(widget.sale.numberLabel, tone: StatusTone.blue),
      body: [
        SummaryRow('Remaining', formatMoney(widget.sale.remaining), bold: true),
        _gap(),
        _pair(
          _labelled(
            'Cash',
            KitTextField(
              fieldKey: const ValueKey('salesman_cash'),
              controller: _cash,
              numeric: true,
              hint: '0',
              onChanged: changed,
            ),
          ),
          _labelled(
            'Bank',
            KitTextField(
              fieldKey: const ValueKey('salesman_bank'),
              controller: _bank,
              numeric: true,
              hint: '0',
              onChanged: changed,
            ),
          ),
        ),
        if (_money(_bank) > 0) ...[
          _gap(),
          BankPicker(choice: _bankChoice, onChanged: () => setState(() {})),
        ],
        _hint(
          _after < 0
              ? '${formatMoney(-_after)} too much'
              : '${formatMoney(_after)} remaining after this',
          color: _after < 0 ? AppDesign.amountRed : null,
        ),
      ],
      actions: _buttons(
        context,
        label: 'Save payment',
        onSave:
            _paying > 0 &&
                _after >= 0 &&
                !(_money(_bank) > 0 && _bankChoice.missing)
            ? _save
            : null,
      ),
    );
  }
}
