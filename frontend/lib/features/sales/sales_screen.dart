import 'package:material_ui/material_ui.dart';

import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../../core/theme/app_design.dart';
import 'new_sale_screen.dart';

import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// The POS tab (Round 3, mockups 09/10): the New sale cart IS the tab — no
/// extra "+" step. After every sale the cart resets for the next customer.
class SalesScreen extends StatefulWidget {
  final SaleRepository saleRepository;
  final ShiftRepository shiftRepository;

  /// Store-scoped stock lookup. Without it nothing can be sold here.
  final PosInventoryRepository? inventoryRepository;

  /// Customer directory: every sale is booked against a customer.
  final CreditRepository? creditRepository;
  final String deviceId;
  final User currentUser;
  final VoidCallback onSaleCompleted;

  /// ⋮ shortcuts (hidden when null).
  final VoidCallback? onOpenSalesHistory;
  final VoidCallback? onOpenPickups;

  const SalesScreen({
    super.key,
    required this.saleRepository,
    required this.shiftRepository,
    this.inventoryRepository,
    this.creditRepository,
    required this.deviceId,
    required this.currentUser,
    required this.onSaleCompleted,
    this.onOpenSalesHistory,
    this.onOpenPickups,
  });

  @override
  State<SalesScreen> createState() => SalesScreenState();
}

class SalesScreenState extends State<SalesScreen> {
  final _saleKey = GlobalKey<NewSaleScreenState>();
  @override
  void initState() {
    super.initState();
    loadShift();
  }

  /// The shell's tab hook: make sure the perpetual shift is open.
  Future<void> refresh() async {
    await Future.wait([
      loadShift(),
      if (_saleKey.currentState != null) _saleKey.currentState!.refresh(),
    ]);
  }

  /// Guarantees a perpetual open shift so a sale can always be recorded. Safe
  /// to call again from the shell's refresh hook (it is idempotent).
  Future<void> loadShift() async {
    try {
      await widget.shiftRepository.ensureActiveShift(
        widget.currentUser.id,
        userId: widget.currentUser.id,
      );
    } catch (_) {
      // A missing shift surfaces at post time inside the sale form.
    }
  }

  @override
  Widget build(BuildContext context) {
    final inventory = widget.inventoryRepository;
    if (inventory == null || widget.creditRepository == null) {
      return Scaffold(
        backgroundColor: AppDesign.screenBg,
        appBar: const AppTopBar(title: 'New sale', showBack: false),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              'Selling is not available on this device',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: AppDesign.textMuted,
                fontSize: 14,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ),
        ),
      );
    }
    return NewSaleScreen(
      key: _saleKey,
      saleRepository: widget.saleRepository,
      shiftRepository: widget.shiftRepository,
      inventoryRepository: inventory,
      creditRepository: widget.creditRepository,
      deviceId: widget.deviceId,
      currentUser: widget.currentUser,
      embedded: true,
      onOpenSalesHistory: widget.onOpenSalesHistory,
      onOpenPickups: widget.onOpenPickups,
      onSaleCompleted: (_) => widget.onSaleCompleted(),
    );
  }
}
