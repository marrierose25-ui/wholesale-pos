import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/salesman.dart';

import '../../core/feedback/feedback.dart';
import '../../core/payments/bank_picker.dart';
import '../../core/payments/money_back.dart';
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
  ProductRepository? products,
}) => _show(
  context,
  _ItemDialog(
    repository: repository,
    book: book,
    userId: userId,
    item: item,
    products: products,
  ),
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

String salesmanPaymentWay(SalesmanPayment p) =>
    p.method == 'CASH' ? 'Cash' : bankLabel(p.bankName);

/// The owner's answer to a payment that waits. True when it was saved.
Future<bool> decideSalesmanPayment(
  BuildContext context, {
  required SalesmanRepository repository,
  required SalesmanSale sale,
  required SalesmanPayment payment,
  required String userId,
  required bool approve,
}) async =>
    await runAction<bool>(
      context,
      action: () async {
        await (approve ? repository.approvePayment : repository.rejectPayment)(
          payment,
          userId: userId,
        );
        return true;
      },
      successTitle: approve ? 'Payment approved' : 'Payment rejected',
      successDetail: (_) =>
          '${sale.numberLabel} · ${formatMoney(payment.amountMinorUnits)}',
      failTitle: approve ? 'Payment not approved' : 'Payment not rejected',
    ) ==
    true;

/// The owner's undo of a payment that counts. True when it was saved.
Future<bool> undoSalesmanPayment(
  BuildContext context, {
  required SalesmanRepository repository,
  required SalesmanSale sale,
  required SalesmanPayment payment,
  required String userId,
}) async =>
    await runAction<bool>(
      context,
      action: () async {
        await repository.undoPayment(payment, userId: userId);
        return true;
      },
      successTitle: 'Payment undone',
      successDetail: (_) =>
          '${sale.numberLabel} · ${formatMoney(payment.amountMinorUnits)}',
      failTitle: 'Payment not undone',
    ) ==
    true;

/// Goods of a given sale that come back. Owner only. True when saved.
Future<bool> showSalesmanReturnDialog(
  BuildContext context, {
  required SalesmanRepository repository,
  required SalesmanSale sale,
  required String userId,
}) => _show(
  context,
  _ReturnDialog(repository: repository, sale: sale, userId: userId),
);

Future<bool> showSalesmanPayDialog(
  BuildContext context, {
  required bool owner,
  required SalesmanRepository repository,
  required SalesmanSale sale,
  required String userId,
}) => _show(
  context,
  _PayDialog(repository: repository, sale: sale, userId: userId, owner: owner),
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

  /// The Inventory, for name suggestions.
  final ProductRepository? products;

  const _ItemDialog({
    required this.repository,
    required this.book,
    required this.userId,
    this.item,
    this.products,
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

  /// Every name already in use here or in Inventory, with its unit.
  late final Map<String, String> _known = {
    for (final i in widget.book.items) i.baseName: i.unit,
  };

  @override
  void initState() {
    super.initState();
    if (_old == null) _loadInventory();
  }

  Future<void> _loadInventory() async {
    try {
      final products = await widget.products?.getAllActive() ?? const [];
      final have = {for (final n in _known.keys) n.toLowerCase()};
      if (!mounted) return;
      setState(() {
        for (final p in products) {
          if (have.add(p.name.toLowerCase())) _known[p.name] = p.unit;
        }
      });
    } catch (_) {
      // Only suggestions: the name can still be typed.
    }
  }

  /// Names that hold every typed word: "indo 50" finds "Indomie 50g".
  List<String> get _suggestions {
    final typed = _name.text.trim().toLowerCase();
    if (_old != null || typed.isEmpty) return const [];
    final words = typed.split(RegExp(r'\s+'));
    if (_known.keys.any((n) => n.toLowerCase() == typed)) return const [];
    return _known.keys
        .where((n) => words.every(n.toLowerCase().contains))
        .take(6)
        .toList();
  }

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
        if (_suggestions.isNotEmpty) ...[
          _hint('Already in the app:'),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final n in _suggestions)
                TopBarPill(
                  label: n,
                  onTap: () => setState(() {
                    _name.text = n;
                    _unit.text = _known[n]!;
                  }),
                ),
            ],
          ),
        ],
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
  int get _paid => (widget.sale?.paid ?? 0) + (widget.sale?.waiting ?? 0);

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
  final bool owner;

  const _PayDialog({
    required this.owner,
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
  int get _after => widget.sale.payable - _paying;
  bool get _unreadable => moneyUnreadable(_cash) || moneyUnreadable(_bank);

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
      successTitle: widget.owner ? 'Payment saved' : 'Sent to the owner',
      successDetail: (_) => !widget.owner
          ? 'It counts when the owner approves it.'
          : _after == 0 ? 'Paid' : '${formatMoney(_after)} remaining',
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
        SummaryRow('Remaining', formatMoney(widget.sale.payable), bold: true),
        if (widget.sale.waiting > 0)
          SummaryRow(
            'Waiting for the owner',
            formatMoney(widget.sale.waiting),
            tone: SummaryTone.amber,
          ),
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
          _unreadable
              ? moneyHelp
              : _after < 0
              ? '${formatMoney(-_after)} too much'
              : '${formatMoney(_after)} remaining after this',
          color: _unreadable || _after < 0 ? AppDesign.amountRed : null,
        ),
        if (!widget.owner) _hint('The owner approves it before it counts.'),
      ],
      actions: _buttons(
        context,
        label: widget.owner ? 'Save payment' : 'Send to the owner',
        onSave:
            !_unreadable &&
                _paying > 0 &&
                _after >= 0 &&
                !(_money(_bank) > 0 && _bankChoice.missing)
            ? _save
            : null,
      ),
    );
  }
}

class _ReturnDialog extends StatefulWidget {
  final SalesmanRepository repository;
  final SalesmanSale sale;
  final String userId;

  const _ReturnDialog({
    required this.repository,
    required this.sale,
    required this.userId,
  });

  @override
  State<_ReturnDialog> createState() => _ReturnDialogState();
}

class _ReturnDialogState extends State<_ReturnDialog> {
  final _qty = TextEditingController();
  final _reason = TextEditingController();
  final _way = MoneyBackChoice();

  @override
  void dispose() {
    _qty.dispose();
    _reason.dispose();
    _way.cash.dispose();
    _way.bank.dispose();
    super.dispose();
  }

  int get _qtyMilli => _milli(_qty);
  int get _back => _qtyMilli > 0 ? widget.sale.refundForReturn(_qtyMilli) : 0;

  String? get _problem {
    if (_qtyMilli <= 0 || _qtyMilli > widget.sale.returnableMilliunits) {
      return 'The customer has only '
          '${formatQty(widget.sale.returnableMilliunits, widget.sale.unit)}.';
    }
    if (_reason.text.trim().isEmpty) return 'Write the reason.';
    return null;
  }

  Future<void> _save() async {
    final navigator = Navigator.of(context);
    final sale = widget.sale;
    final back = _back;
    final done = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.returnGoods(
          sale.id,
          quantityMilliunits: _qtyMilli,
          reason: _reason.text.trim(),
          refund: back > 0 ? _way.way : null,
          userId: widget.userId,
        );
        return true;
      },
      successTitle: 'Goods returned',
      successDetail: (_) =>
          '${formatQty(_qtyMilli, sale.unit)} of ${sale.numberLabel}',
      failTitle: 'Return not saved',
    );
    if (done == true) navigator.pop(true);
  }

  @override
  Widget build(BuildContext context) {
    void changed(String _) => setState(() {});
    final sale = widget.sale;
    final back = _back;
    final problem = _problem;
    return KitDialog(
      title: 'Return goods',
      badge: StatusChip(sale.numberLabel, tone: StatusTone.blue),
      body: [
        SummaryRow('Still with the customer',
            formatQty(sale.returnableMilliunits, sale.unit)),
        _gap(),
        _labelled(
          'Quantity (${sale.unit})',
          KitTextField(
            fieldKey: const ValueKey('salesman_return_qty'),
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
            fieldKey: const ValueKey('salesman_return_reason'),
            controller: _reason,
            hint: 'Damaged',
            onChanged: changed,
          ),
        ),
        if (back > 0) ...[
          const KitDivider(),
          SummaryRow('Money back', formatMoney(back), bold: true),
          const SizedBox(height: 6),
          MoneyBackPicker(
            choice: _way,
            total: back,
            onChanged: () => setState(() {}),
          ),
        ],
        if (problem != null && _qty.text.isNotEmpty)
          _hint(problem, color: AppDesign.amountRed),
      ],
      actions: _buttons(
        context,
        label: 'Return goods',
        onSave: problem == null &&
                _qtyMilli > 0 &&
                _reason.text.trim().isNotEmpty &&
                (back == 0 || _way.ready(back))
            ? _save
            : null,
      ),
    );
  }
}
