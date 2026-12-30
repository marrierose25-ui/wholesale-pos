import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoIcons;
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../theme/app_design.dart';
import '../theme/ui_kit/ui_kit.dart';

/// Reads the banks the owner wrote in Settings. Set at the composition root,
/// like the print header, so every payment window can ask without the backend.
Future<List<String>> Function()? bankListLoader;

/// "Bank · CBE", or only "Bank" when no bank was chosen.
String bankLabel(String? bankName) =>
    bankName == null ? 'Bank' : 'Bank · $bankName';

/// The bank chosen in one payment window.
class BankChoice extends ChangeNotifier {
  List<String> banks = const [];
  String? name;
  bool _disposed = false;

  /// [name] is the bank an edited payment already has.
  BankChoice({this.name}) {
    load();
  }

  /// The money went to a bank and nobody said which one.
  bool get missing => banks.isNotEmpty && name == null;

  Future<void> load() async {
    var list = const <String>[];
    try {
      list = await bankListLoader?.call() ?? const [];
    } catch (_) {
      // Without the list the payment is still saved, only without a bank.
    }
    if (_disposed) return;
    final kept = name;
    banks = [...list, if (kept != null && !list.contains(kept)) kept];
    if (banks.length == 1) name = banks.single;
    notifyListeners();
  }

  void choose(String? bank) {
    name = bank;
    notifyListeners();
  }

  /// For the next sale: nothing chosen, unless there is only one bank.
  void reset() {
    name = null;
    load();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// "Which bank?" beside a bank amount. [onChanged] redraws the window that
/// owns [choice], so its save button can follow [BankChoice.missing].
class BankPicker extends StatefulWidget {
  final BankChoice choice;
  final VoidCallback onChanged;
  final Key fieldKey;

  const BankPicker({
    super.key,
    required this.choice,
    required this.onChanged,
    this.fieldKey = const Key('bank_picker'),
  });

  @override
  State<BankPicker> createState() => _BankPickerState();
}

class _BankPickerState extends State<BankPicker> {
  @override
  void initState() {
    super.initState();
    widget.choice.addListener(_changed);
    // The owner may have added a bank since this page was opened.
    widget.choice.load();
  }

  @override
  void dispose() {
    widget.choice.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final choice = widget.choice;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const KitLabel('Which bank?'),
        if (choice.banks.isEmpty)
          Text(
            'The owner can add the banks in Settings, Banks.',
            style: AppDesign.body(color: AppDesign.textMuted, fontSize: 12.5),
          )
        else
          KitSelect<String>(
            key: widget.fieldKey,
            value: choice.name,
            hint: 'Choose bank',
            options: [for (final b in choice.banks) KitOption(b, b)],
            onChanged: choice.choose,
          ),
      ],
    );
  }
}

/// The bank part of one payment, which can be in more than one bank. The first
/// amount field belongs to the window; [BankSplitFields] shows the rest.
class BankSplit {
  final List<({TextEditingController amount, BankChoice choice})> rows = [];

  BankSplit([List<BankPart> parts = const []]) {
    if (parts.isEmpty) _add();
    for (final p in parts) {
      _add(MoneyUtils.minorUnitsToString(p.amount), p.name);
    }
  }

  void _add([String text = '', String? name]) => rows.add((
    amount: TextEditingController(text: text),
    choice: BankChoice(name: name),
  ));

  void addBank() => _add();

  void removeAt(int i) {
    final row = rows.removeAt(i);
    // Its field is still on the screen until the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      row.amount.dispose();
      row.choice.dispose();
    });
  }

  TextEditingController get first => rows.first.amount;

  /// One bank takes [text]; the others go.
  void setOnly(String text) {
    while (rows.length > 1) {
      removeAt(rows.length - 1);
    }
    first.text = text;
  }

  /// For the next sale.
  void reset() {
    setOnly('');
    rows.first.choice.reset();
  }

  static int? _amount(TextEditingController field) {
    final text = field.text.trim();
    return text.isEmpty ? 0 : MoneyUtils.stringToMinorUnits(text);
  }

  /// All the bank money; null when an amount cannot be read.
  int? get total {
    var sum = 0;
    for (final r in rows) {
      final amount = _amount(r.amount);
      if (amount == null) return null;
      sum += amount;
    }
    return sum;
  }

  /// Whether the banks are on the screen. A half-typed amount in the second
  /// one must not take its own box away.
  bool get isUsed => rows.length > 1 || (total ?? 0) > 0;

  List<BankPart> get parts => [
    for (final r in rows)
      if (_amount(r.amount) case final a? when a > 0)
        (name: r.choice.name, amount: a),
  ];

  /// What still has to be chosen, in one sentence.
  String? get problem {
    final names = <String?>{};
    for (final r in rows) {
      if ((_amount(r.amount) ?? 0) == 0) continue;
      if (r.choice.missing) return 'Choose which bank the money went into.';
      if (!names.add(r.choice.name)) {
        return 'The same bank is there twice. Put its money together.';
      }
    }
    return null;
  }

  void dispose() {
    for (final r in rows) {
      r.amount.dispose();
      r.choice.dispose();
    }
  }
}

/// The bank of the first amount, and a row for every other bank.
class BankSplitFields extends StatelessWidget {
  final BankSplit split;
  final VoidCallback onChanged;

  const BankSplitFields({
    super.key,
    required this.split,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      BankPicker(choice: split.rows.first.choice, onChanged: onChanged),
      for (var i = 1; i < split.rows.length; i++) ...[
        const SizedBox(height: 10),
        Row(
          key: ObjectKey(split.rows[i]),
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: BankPicker(
                fieldKey: Key('bank_picker_$i'),
                choice: split.rows[i].choice,
                onChanged: onChanged,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: KitTextField(
                fieldKey: Key('bank_amount_$i'),
                controller: split.rows[i].amount,
                numeric: true,
                alignRight: true,
                bold: true,
                hint: '0',
                onChanged: (_) => onChanged(),
              ),
            ),
            IconButton(
              key: Key('bank_remove_$i'),
              tooltip: 'Remove this bank',
              icon: const Icon(CupertinoIcons.xmark, size: 18),
              onPressed: () {
                split.removeAt(i);
                onChanged();
              },
            ),
          ],
        ),
      ],
      if (split.rows.length < split.rows.first.choice.banks.length)
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            key: const Key('bank_add'),
            onPressed: () {
              split.addBank();
              onChanged();
            },
            child: const Text('Add another bank'),
          ),
        ),
    ],
  );
}
