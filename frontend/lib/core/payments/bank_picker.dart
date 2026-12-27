import 'package:material_ui/material_ui.dart';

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

  const BankPicker({super.key, required this.choice, required this.onChanged});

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
            key: const Key('bank_picker'),
            value: choice.name,
            hint: 'Choose bank',
            options: [for (final b in choice.banks) KitOption(b, b)],
            onChanged: choice.choose,
          ),
      ],
    );
  }
}
