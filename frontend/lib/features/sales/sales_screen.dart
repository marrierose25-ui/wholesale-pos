import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_core/pos_core.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart' show CloudInventoryConflictException;
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../../core/theme/app_design.dart';
import '../../core/theme/app_theme.dart';

/// The POS screen. The redesign trims it to a single action: tapping "New
/// Sale" opens a compact dialog that captures one item (name, unit, quantity,
/// price) and a payment method, then records the sale and hands off to the
/// register. No cart, no saved names, no receipt printing.
class SalesScreen extends StatefulWidget {
  final SaleRepository saleRepository;
  final ShiftRepository shiftRepository;

  /// Direct-deduction inventory lookup for the New Sale dialog. Null on
  /// backends without the inventory foundation — the dialog then stays
  /// manual-only, exactly as before.
  final PosInventoryRepository? inventoryRepository;
  final String deviceId;
  final User currentUser;
  final VoidCallback onSaleCompleted;

  const SalesScreen({
    super.key,
    required this.saleRepository,
    required this.shiftRepository,
    this.inventoryRepository,
    required this.deviceId,
    required this.currentUser,
    required this.onSaleCompleted,
  });

  @override
  State<SalesScreen> createState() => SalesScreenState();
}

class SalesScreenState extends State<SalesScreen> {
  bool _isProcessing = false;
  Shift? _activeShift;

  /// Today's tally for the status strip — loaded silently and refreshed
  /// after every recorded sale so the numbers are never stale.
  Map<String, int> _todayStats = const {};

  @override
  void initState() {
    super.initState();
    loadShift();
    _loadTodayStats();
  }

  Future<void> _loadTodayStats() async {
    try {
      final stats = await widget.saleRepository.getDashboardStats(
        userId: widget.currentUser.id,
        period: DateRange.today(),
      );
      if (mounted) setState(() => _todayStats = stats);
    } catch (_) {
      // The strip is decorative context — a failed read just leaves dashes.
    }
  }

  /// The POS header's refresh action and the shell's tab hook: re-read the
  /// tally and make sure the shift is still open. The tally used to refresh
  /// only after a recorded sale, so landing on a stale tab showed yesterday's
  /// numbers until the next sale.
  Future<void> refresh() async {
    await Future.wait<void>([loadShift(), _loadTodayStats()]);
  }

  /// Guarantees a perpetual open shift so a sale can always be recorded. Safe
  /// to call again from the shell's refresh hook (it is idempotent).
  Future<void> loadShift() async {
    try {
      final shift = await widget.shiftRepository.ensureActiveShift(
        widget.currentUser.id,
        userId: widget.currentUser.id,
      );
      if (mounted) setState(() => _activeShift = shift);
    } catch (_) {
      if (mounted) setState(() => _activeShift = null);
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// iOS bottom sheet for the sale flow: slides up from the bottom, capped at
  /// 560px and centered on wide screens, 28px top corners, systemBackground.
  /// barrierDismissible stays false — a half-typed sale is data loss.
  Future<T?> _showSaleSheet<T>(Widget child) {
    return showCupertinoModalPopup<T>(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        // barrierDismissible only blocks taps on the scrim. The Android back
        // button still popped the route and threw the typed sale away, so the
        // sheet opts out too and leaves Cancel as the single, deliberate way
        // out.
        canPop: false,
        child: CupertinoTheme(
          data: CupertinoThemeData(brightness: Theme.of(context).brightness),
          child: Align(
            alignment: Alignment.bottomCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Container(
                decoration: BoxDecoration(
                  color: AppDesign.card,
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(28),
                  ),
                  boxShadow: AppDesign.cardShadow(),
                ),
                clipBehavior: Clip.antiAlias,
                // The sheet body is Material (TextField, SnackBar, chips), but
                // a Cupertino modal popup supplies no Material ancestor.
                // Without this the New Sale sheet throws "No Material widget
                // found" the moment it opens. Transparency keeps the sheet
                // colour above.
                child: Material(
                  type: MaterialType.transparency,
                  child: SafeArea(top: false, child: child),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _newSale() async {
    if (_isProcessing) return;
    final draft = await _showSaleSheet<_SaleDraft>(
      _SaleDialog(inventoryRepository: widget.inventoryRepository),
    );
    if (draft == null) return;
    if (!mounted) return;

    // Second step: choose how the sale is settled and why. Back/cancel returns
    // null and abandons the sale without saving anything.
    final settlement = await _showSaleSheet<_SaleSettlement>(
      _PaymentDialog(draft: draft),
    );
    if (settlement == null) return;

    setState(() => _isProcessing = true);
    String? attemptedReceiptNumber;
    try {
      final shift =
          _activeShift ??
          await widget.shiftRepository.ensureActiveShift(
            widget.currentUser.id,
            userId: widget.currentUser.id,
          );
      final receiptNumber = await widget.saleRepository.nextReceiptNumber(
        userId: widget.currentUser.id,
      );
      attemptedReceiptNumber = receiptNumber;
      final now = DateTime.now();
      final saleId = const Uuid().v4();
      final lineTotal = draft.lineTotalMinorUnits;

      final item = SaleItem(
        id: const Uuid().v4(),
        saleId: saleId,
        productId: draft.productId,
        stockStoreId: draft.stockStoreId,
        productNameSnapshot: draft.name,
        unitPriceSnapshotMinorUnits: draft.unitPriceMinorUnits,
        quantityText: draft.quantityText,
        billingQuantityMilliunits: draft.billingQuantityMilliunits,
        lineDiscountMinorUnits: 0,
        lineTotalMinorUnits: lineTotal,
        notes: settlement.reason,
      );

      final sale = Sale(
        id: saleId,
        receiptNumber: receiptNumber,
        cashierId: widget.currentUser.id,
        deviceId: widget.deviceId,
        shiftId: shift.id,
        paymentMethod: settlement.paymentMethod,
        subtotalMinorUnits: lineTotal,
        discountMinorUnits: 0,
        totalMinorUnits: lineTotal,
        amountPaidMinorUnits: lineTotal,
        changeMinorUnits: 0,
        createdAt: now,
        items: [item],
      );

      await widget.saleRepository.saveSale(sale);
      // Confirm the receipt out loud: a loan sale moves no money, so without
      // this the dashboard and the drawer would look unchanged and the cashier
      // could think the sale was never recorded.
      final methodLabel = switch (settlement.paymentMethod) {
        'LOAN' => 'Loan (on credit)',
        'BANK' => 'Bank transfer',
        _ => 'Cash',
      };
      _showMessage(
        'Sale $receiptNumber recorded · '
        '${MoneyUtils.formatBr(lineTotal)} · $methodLabel',
      );
      // Refresh every data screen and switch the shell to the Register tab so
      // the cashier immediately sees the drawer move.
      widget.onSaleCompleted();
      _loadTodayStats();
    } on CloudInventoryConflictException {
      if (!mounted) return;
      _showMessage(
        'Sale ${attemptedReceiptNumber ?? 'recorded'} was recorded, but its '
        'stock deduction needs owner review. Do not enter this sale again.',
      );
      widget.onSaleCompleted();
      _loadTodayStats();
    } catch (e) {
      if (!mounted) return;
      _showMessage(
        'Failed to save sale: ${e.toString().replaceAll('Exception: ', '')}',
      );
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppBar(
        title: const Text('Point of Sale'),
        actions: [
          IconButton(
            icon: const Icon(CupertinoIcons.arrow_clockwise),
            onPressed: refresh,
          ),
          const SizedBox(width: 16),
        ],
      ),
      body: AppBackground(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: FadeSlideIn(
              child: GlassCard(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 32,
                    vertical: 40,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Today's tally — quiet context above the one action.
                      Row(
                        children: [
                          Expanded(
                            child: _todayStat(
                              'Sales today',
                              '${_todayStats['sales_count'] ?? 0}',
                            ),
                          ),
                          Container(
                            width: 1,
                            height: 30,
                            color: AppDesign.stroke,
                          ),
                          Expanded(
                            child: _todayStat(
                              "Today's total",
                              MoneyUtils.formatBr(_todayStats['revenue'] ?? 0),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 28),
                      // The + circle is the one and only action: tap it to
                      // ring up a sale. No labels, no descriptions.
                      CupertinoButton(
                        padding: EdgeInsets.zero,
                        color: AppDesign.blue,
                        disabledColor: AppDesign.blue.withValues(alpha: 0.4),
                        borderRadius: BorderRadius.circular(44),
                        onPressed: _isProcessing ? null : _newSale,
                        child: SizedBox(
                          width: 88,
                          height: 88,
                          child: Center(
                            child: AnimatedSwitcher(
                              duration: const Duration(milliseconds: 180),
                              child: _isProcessing
                                  ? const SizedBox(
                                      key: ValueKey('spinner'),
                                      width: 34,
                                      height: 34,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 3,
                                        color: AppDesign.onBlue,
                                      ),
                                    )
                                  : const Icon(
                                      key: ValueKey('plus'),
                                      CupertinoIcons.plus,
                                      size: 48,
                                      color: AppDesign.onBlue,
                                    ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// One cell of the today's-tally strip: a small secondary label over a
  /// bold tabular figure, centered in its half of the row.
  Widget _todayStat(String label, String value) {
    return Column(
      children: [
        Text(
          label,
          style: TextStyle(
            color: AppDesign.textLo,
            fontSize: 12,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.2,
          ),
        ),
        const SizedBox(height: 4),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            value,
            style: TextStyle(
              color: AppDesign.textHi,
              fontSize: 20,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.4,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }
}

/// The values captured by [SalesScreen]'s sale dialog, already parsed into the
/// minor-unit / milliunit space the repositories expect.
class _SaleDraft {
  final String name;

  /// The catalogue product id for an inventory-linked line, or `'MANUAL'`
  /// for a freely typed one. Manual lines never carry [stockStoreId].
  final String productId;

  /// The direct-deduction store the stock comes out of. Null for manual
  /// items and whenever no store was picked.
  final String? stockStoreId;

  /// Store display name for the payment-step summary; null on manual lines.
  final String? storeName;
  final String unit;
  final String quantityText;
  final int? billingQuantityMilliunits;
  final int unitPriceMinorUnits;
  final int lineTotalMinorUnits;

  const _SaleDraft({
    required this.name,
    required this.productId,
    required this.stockStoreId,
    required this.storeName,
    required this.unit,
    required this.quantityText,
    required this.billingQuantityMilliunits,
    required this.unitPriceMinorUnits,
    required this.lineTotalMinorUnits,
  });
}

/// The settlement chosen on step two. The reason rides on the sale's line-item
/// notes, which already syncs end to end, so no schema change is needed and the
/// cloud keeps the audit trail with the sale it explains.
class _SaleSettlement {
  final String paymentMethod;
  final String reason;

  const _SaleSettlement({required this.paymentMethod, required this.reason});
}

/// A focused one-item sale dialog: store picker, Name, Unit, Quantity, Price
/// with a live Total. When a direct-deduction store is picked, typing a name
/// searches that store's stock and tapping a suggestion locks the line to the
/// catalogue product (name/unit read-only, catalogue price prefilled but
/// editable); anything typed without picking a suggestion stays a manual
/// item. The payment method is chosen on the following screen, so this dialog
/// stays short enough to remain fully visible above the on-screen keyboard.
class _SaleDialog extends StatefulWidget {
  final PosInventoryRepository? inventoryRepository;

  const _SaleDialog({this.inventoryRepository});

  @override
  State<_SaleDialog> createState() => _SaleDialogState();
}

class _SaleDialogState extends State<_SaleDialog> {
  final _nameController = TextEditingController();
  final _unitController = TextEditingController();
  // Starts empty on purpose: the cashier must type the quantity, so a stray
  // "1" can never be posted by accident.
  final _quantityController = TextEditingController();
  final _priceController = TextEditingController();

  List<PosSellableStore> _stores = const [];
  bool _storesLoading = false;
  PosSellableStore? _selectedStore;
  PosInventoryProductMatch? _selectedMatch;
  List<PosInventoryProductMatch> _matches = const [];
  bool _searching = false;
  Timer? _searchDebounce;

  /// Bumped on every input that invalidates an in-flight search so a slow
  /// earlier response can never overwrite newer results.
  int _searchSeq = 0;

  String? _error;
  String? _inventoryLoadError;
  String? _searchError;

  bool get _inventoryEnabled => widget.inventoryRepository != null;

  @override
  void initState() {
    super.initState();
    _loadStores();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _nameController.dispose();
    _unitController.dispose();
    _quantityController.dispose();
    _priceController.dispose();
    super.dispose();
  }

  Future<void> _loadStores() async {
    final repo = widget.inventoryRepository;
    if (repo == null) return;
    setState(() => _storesLoading = true);
    try {
      final stores = await repo.getSellableStores();
      if (mounted) {
        setState(() {
          _stores = stores;
          _storesLoading = false;
        });
      }
    } catch (_) {
      // Manual entry remains available, but a failed lookup must not appear
      // identical to a store with no inventory association.
      if (mounted) {
        setState(() {
          _storesLoading = false;
          _inventoryLoadError =
              'Could not load POS stores. Inventory lookup is unavailable; '
              'manual entries will not deduct stock.';
        });
      }
    }
  }

  void _onStoreChanged(PosSellableStore? store) {
    setState(() {
      _selectedStore = store;
      // A different store means different stock: drop any picked product and
      // stale suggestions, and unlock the fields back to manual entry.
      _selectedMatch = null;
      _matches = const [];
      _searching = false;
      _searchSeq++;
      _searchDebounce?.cancel();
      _unitController.clear();
      _error = null;
      _searchError = null;
    });
    _maybeSearch();
  }

  void _onNameChanged(String _) {
    setState(() {
      _error = null;
      _searchError = null;
    });
    _maybeSearch();
  }

  /// Debounced product search, scoped to the explicitly selected store. With
  /// no store picked (or a suggestion already chosen) nothing is searched —
  /// inventory linking can only happen through an explicit store + tap.
  void _maybeSearch() {
    _searchDebounce?.cancel();
    final repo = widget.inventoryRepository;
    final store = _selectedStore;
    final query = _nameController.text.trim();
    _searchSeq++;
    if (repo == null ||
        store == null ||
        _selectedMatch != null ||
        query.length < 2) {
      if (_matches.isNotEmpty || _searching) {
        setState(() {
          _matches = const [];
          _searching = false;
        });
      }
      return;
    }
    setState(() => _searching = true);
    final seq = _searchSeq;
    _searchDebounce = Timer(const Duration(milliseconds: 300), () async {
      try {
        final results = await repo.searchProducts(
          storeId: store.id,
          query: query,
        );
        if (!mounted || seq != _searchSeq) return;
        setState(() {
          _matches = results;
          _searching = false;
          _searchError = null;
        });
      } catch (_) {
        if (!mounted || seq != _searchSeq) return;
        setState(() {
          _matches = const [];
          _searching = false;
          _searchError =
              'Product search failed. Check connection and retry; '
              'manual entry will not deduct inventory.';
        });
      }
    });
  }

  void _selectMatch(PosInventoryProductMatch match) {
    setState(() {
      _selectedMatch = match;
      _matches = const [];
      _searching = false;
      _searchSeq++;
      _searchDebounce?.cancel();
      _nameController.text = match.product.name;
      _unitController.text = match.product.unit;
      // Catalogue price is only a starting point — the cashier can still
      // negotiate it in the price field before tapping Next.
      _priceController.text = MoneyUtils.minorUnitsToString(
        match.product.sellingPriceMinorUnits,
      );
      _error = null;
    });
  }

  /// Drops the catalogue link so the line goes back to a freely editable
  /// manual item. The typed name and negotiated price are kept.
  void _clearMatch() {
    setState(() {
      _selectedMatch = null;
      _matches = const [];
      _searching = false;
      _searchSeq++;
      _unitController.clear();
      _error = null;
    });
    _maybeSearch();
  }

  /// Context hint under the Name field, explaining how the line will be
  /// recorded: catalogue-linked, manual, or waiting on a store pick.
  String? get _nameHelperText {
    if (!_inventoryEnabled) return null;
    if (_inventoryLoadError != null) return _inventoryLoadError;
    if (_searchError != null) return _searchError;
    final match = _selectedMatch;
    if (match != null) {
      final stock = MoneyUtils.milliunitsToString(match.onHandMilliunits);
      final unit = match.product.unit;
      final stockLabel = unit.isEmpty ? stock : '$stock $unit';
      return 'Catalogue item — $stockLabel in stock. '
          'Name and unit are locked.';
    }
    if (_selectedStore == null) {
      return 'Pick a store to search stock — or keep typing for a manual item.';
    }
    return 'Pick a suggestion to deduct stock — or keep typing for a manual item.';
  }

  /// The store picker. Nothing is pre-selected — even a single store must be
  /// chosen explicitly before inventory suggestions appear. Manual sales do
  /// not depend on it at all.
  Widget _storeField() {
    final hint = _storesLoading
        ? 'Loading stores…'
        : _stores.isEmpty
        ? 'No stores — manual sales only'
        : 'Select a store (optional)';
    return DropdownButtonFormField<PosSellableStore>(
      initialValue: _selectedStore,
      isDense: true,
      isExpanded: true,
      decoration: InputDecoration(labelText: 'Sell from store', hintText: hint),
      items: [
        for (final store in _stores)
          DropdownMenuItem(value: store, child: Text(store.name)),
      ],
      onChanged: _storesLoading || _stores.isEmpty ? null : _onStoreChanged,
    );
  }

  /// Debounced-search feedback plus the suggestion list. Each row shows the
  /// product name, unit, catalogue selling price, and the stock on hand in
  /// the selected store — never the purchase/cost price.
  Widget _matchResults() {
    if (_searching && _matches.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 6),
        child: SizedBox(
          height: 18,
          width: 18,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    return Container(
      constraints: const BoxConstraints(maxHeight: 220),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppTheme.border),
      ),
      child: ListView.separated(
        shrinkWrap: true,
        padding: EdgeInsets.zero,
        itemCount: _matches.length,
        separatorBuilder: (_, _) =>
            Divider(height: 1, color: AppTheme.border),
        itemBuilder: (context, index) => _matchTile(_matches[index]),
      ),
    );
  }

  Widget _matchTile(PosInventoryProductMatch match) {
    final product = match.product;
    final stock = MoneyUtils.milliunitsToString(match.onHandMilliunits);
    final stockLabel = product.unit.isEmpty
        ? '$stock in stock'
        : '$stock ${product.unit} in stock';
    return InkWell(
      onTap: () => _selectMatch(match),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              product.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 2),
            Text(
              '${product.unit} · '
              '${MoneyUtils.formatBr(product.sellingPriceMinorUnits)} · '
              '$stockLabel',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppTheme.muted, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  int? get _quantityMilliunits =>
      MoneyUtils.stringToMilliunits(_quantityController.text);

  int? get _priceMinorUnits =>
      MoneyUtils.stringToMinorUnits(_priceController.text);

  int? get _lineTotalMinorUnits {
    final price = _priceMinorUnits;
    final quantity = _quantityMilliunits;
    if (price == null || quantity == null) return null;
    return MoneyUtils.tryLineTotalMinorUnits(price, quantity);
  }

  String get _quantityText {
    final quantity = _quantityController.text.trim();
    final unit = _selectedMatch?.product.unit ?? _unitController.text.trim();
    return unit.isEmpty ? quantity : '$quantity $unit';
  }

  void _submit() {
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'Enter what was sold.');
      return;
    }
    final price = _priceMinorUnits;
    if (price == null || price <= 0) {
      setState(() => _error = 'Enter a valid price in Br.');
      return;
    }
    final quantity = _quantityMilliunits;
    if (quantity == null || quantity <= 0) {
      setState(() => _error = 'Enter a quantity like 2 or 1.5.');
      return;
    }
    final lineTotal = _lineTotalMinorUnits;
    if (lineTotal == null) {
      setState(() => _error = 'The calculated total is too large.');
      return;
    }
    final match = _selectedMatch;
    // Payment method is chosen on the next screen, so the fields here stay
    // fully visible even while the on-screen keyboard is up.
    Navigator.of(context).pop(
      _SaleDraft(
        name: name,
        productId: match?.product.id ?? 'MANUAL',
        stockStoreId: match == null ? null : _selectedStore?.id,
        storeName: match == null ? null : _selectedStore?.name,
        unit: match?.product.unit ?? _unitController.text.trim(),
        quantityText: _quantityText,
        billingQuantityMilliunits: quantity,
        unitPriceMinorUnits: price,
        lineTotalMinorUnits: lineTotal,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final lineTotal = _lineTotalMinorUnits;
    // The keyboard would otherwise push the dialog's lower fields off-screen
    // (AlertDialog scrolls itself when viewInsets are applied), so neutralise
    // them for the dialog body and cap its height above the keyboard: the
    // fields scroll and the Next button always stays visible.
    final media = MediaQuery.of(context);
    final keyboard = media.viewInsets.bottom;
    final maxBodyHeight = (media.size.height - keyboard - 190).clamp(
      200.0,
      520.0,
    );
    return CupertinoPageScaffold(
      backgroundColor: Colors.transparent,
      navigationBar: CupertinoNavigationBar(
        middle: const Text('New Sale'),
        leading: CupertinoButton(
          padding: EdgeInsets.zero,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        trailing: CupertinoButton(
          padding: EdgeInsets.zero,
          onPressed: _submit,
          child: const Text(
            'Next',
            style: TextStyle(fontWeight: FontWeight.w600),
          ),
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: MediaQuery(
          data: media.copyWith(viewInsets: EdgeInsets.zero),
          child: ConstrainedBox(
            // Cap the sheet at 560 on wide screens but let it shrink to the
            // viewport on a phone, so it never overflows a narrow width.
            constraints: BoxConstraints(
              maxWidth: 560,
              maxHeight: maxBodyHeight,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Flexible(
                  child: SingleChildScrollView(
                    clipBehavior: Clip.none,
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_inventoryEnabled) ...[
                          _storeField(),
                          const SizedBox(height: 12),
                        ],
                        TextField(
                          controller: _nameController,
                          autofocus: true,
                          // Locked once a catalogue suggestion is picked: the
                          // product name is the inventory identity, not free
                          // text. The clear button below unlocks manual entry.
                          readOnly: _selectedMatch != null,
                          textCapitalization: TextCapitalization.sentences,
                          decoration: InputDecoration(
                            labelText: 'Name',
                            hintText: 'What was sold',
                            helperText: _nameHelperText,
                            helperMaxLines: 2,
                            suffixIcon: _selectedMatch == null
                                ? null
                                : IconButton(
                                    icon: const Icon(
                                      CupertinoIcons.clear_circled,
                                    ),
                                    tooltip: 'Enter item manually',
                                    onPressed: _clearMatch,
                                  ),
                          ),
                          onChanged: _onNameChanged,
                        ),
                        if (_searching || _matches.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          _matchResults(),
                        ],
                        const SizedBox(height: 12),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _quantityController,
                                keyboardType:
                                    const TextInputType.numberWithOptions(
                                      decimal: true,
                                    ),
                                decoration: const InputDecoration(
                                  labelText: 'Quantity',
                                  hintText: 'e.g. 2',
                                ),
                                onChanged: (_) => setState(() => _error = null),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: TextField(
                                controller: _unitController,
                                // Catalogue units are the product's own —
                                // read-only once a suggestion is picked.
                                // Manual items keep a freely typed unit.
                                readOnly: _selectedMatch != null,
                                decoration: InputDecoration(
                                  labelText: 'Unit',
                                  hintText: _selectedMatch == null
                                      ? 'e.g. kg, piece, box'
                                      : null,
                                ),
                                onChanged: (_) => setState(() => _error = null),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _priceController,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          decoration: const InputDecoration(
                            labelText: 'Price (Br)',
                            hintText: 'e.g. 500',
                          ),
                          onChanged: (_) => setState(() => _error = null),
                        ),
                        const SizedBox(height: 16),
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: AppDesign.card,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: AppTheme.border),
                          ),
                          child: Row(
                            children: [
                              const Text(
                                'Total',
                                style: TextStyle(fontWeight: FontWeight.w600),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: Alignment.centerRight,
                                  child: AnimatedSwitcher(
                                    duration: const Duration(milliseconds: 160),
                                    child: Text(
                                      lineTotal == null
                                          ? '—'
                                          : MoneyUtils.formatBr(lineTotal),
                                      key: ValueKey(lineTotal),
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 16,
                                        fontFeatures: [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    _error!,
                    style: const TextStyle(
                      color: AppTheme.danger,
                      fontSize: 13,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The second step of the sale: shows the line just entered, asks for the
/// payment method, and requires a reason/reference. Nothing is pre-selected, so
/// the cashier must make an explicit Cash / Bank Transfer / Loan choice before
/// the sale is posted. The reason rides on the line item's notes (which already
/// syncs end to end), so no schema change is needed.
class _PaymentDialog extends StatefulWidget {
  final _SaleDraft draft;

  const _PaymentDialog({required this.draft});

  @override
  State<_PaymentDialog> createState() => _PaymentDialogState();
}

class _PaymentDialogState extends State<_PaymentDialog> {
  final _reasonController = TextEditingController();
  String? _paymentMethod;
  String? _error;

  @override
  void dispose() {
    _reasonController.dispose();
    super.dispose();
  }

  void _complete() {
    final method = _paymentMethod;
    final reason = _reasonController.text.trim();
    if (method == null) {
      setState(() => _error = 'Select a payment method.');
      return;
    }
    if (reason.isEmpty) {
      setState(() => _error = 'Enter a reason for this sale.');
      return;
    }
    Navigator.of(context)
        .pop(_SaleSettlement(paymentMethod: method, reason: reason));
  }

  @override
  Widget build(BuildContext context) {
    // The keyboard lifts the dialog, so the body is capped to the space left
    // above it and scrolls instead of pushing the chips/action off-screen.
    final media = MediaQuery.of(context);
    final keyboard = media.viewInsets.bottom;
    final maxBodyHeight = (media.size.height - keyboard - 200).clamp(
      120.0,
      420.0,
    );
    const methods = <(String, String)>[
      ('CASH', 'Cash'),
      ('BANK', 'Bank'),
      ('LOAN', 'Loan'),
    ];
    final selectedIndex = methods.indexWhere((m) => m.$1 == _paymentMethod);
    return CupertinoPageScaffold(
      backgroundColor: Colors.transparent,
      navigationBar: CupertinoNavigationBar(
        middle: const Text('Payment'),
        leading: CupertinoButton(
          padding: EdgeInsets.zero,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Back'),
        ),
        trailing: CupertinoButton(
          padding: EdgeInsets.zero,
          onPressed: _complete,
          child: const Text(
            'Complete',
            style: TextStyle(fontWeight: FontWeight.w600),
          ),
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: MediaQuery(
          data: media.copyWith(viewInsets: EdgeInsets.zero),
          child: ConstrainedBox(
            // Cap at 560 on wide screens but never exceed the space above the
            // keyboard, so the summary row can't overflow a narrow phone.
            constraints: BoxConstraints(
              maxWidth: 560,
              maxHeight: maxBodyHeight,
            ),
            child: SingleChildScrollView(
              clipBehavior: Clip.none,
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: AppDesign.cardSoft,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.draft.name,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        if (widget.draft.storeName != null) ...[
                          const SizedBox(height: 2),
                          Text(
                            'Store: ${widget.draft.storeName}',
                            style: TextStyle(
                              color: AppTheme.muted,
                              fontSize: 12,
                            ),
                          ),
                        ],
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                widget.draft.quantityText,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: AppTheme.muted),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerRight,
                                child: Text(
                                  MoneyUtils.formatBr(
                                    widget.draft.lineTotalMinorUnits,
                                  ),
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 16,
                                    fontFeatures: [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  PillTabs(
                    labels: [for (final m in methods) m.$2],
                    // -1 == nothing picked yet, so the dialog never implies
                    // Cash is chosen while Complete still rejects the sale.
                    selected: selectedIndex,
                    onSelect: (i) => setState(() {
                      _paymentMethod = methods[i].$1;
                      _error = null;
                    }),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _reasonController,
                    textInputAction: TextInputAction.done,
                    decoration: const InputDecoration(
                      labelText: 'Reason / Reference',
                      hintText: 'Why is this sale being recorded?',
                    ),
                    onChanged: (_) {
                      if (_error != null) setState(() => _error = null);
                    },
                    onSubmitted: (_) => _complete(),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      _error!,
                      style: const TextStyle(
                        color: AppTheme.danger,
                        fontSize: 13,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
