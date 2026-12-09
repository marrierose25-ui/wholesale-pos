import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:uuid/uuid.dart';

import '../../core/theme/app_design.dart';
import 'purchasing_common.dart';

/// New Purchase — the single-screen direct-purchase form behind the
/// Purchased tab's "+" button.
///
/// One page replaces the old three-step flow: receiving store, item rows
/// (product / quantity / unit price / live total), payment method, notes
/// and the grand total, then a single atomic post through
/// [DirectPurchaseRepository.createPurchase]. The durable-intent recovery
/// check runs on open exactly like the old flow so an interrupted purchase
/// is recognized instead of duplicated; [purchaseId] makes retries
/// idempotent.
class NewPurchaseScreen extends StatefulWidget {
  final ProductRepository productRepository;
  final InventoryRepository inventoryRepository;
  final DirectPurchaseRepository repository;
  final String userId;

  /// Fired after a successful post so the caller can refresh history and
  /// nudge sync. The screen pops `true` on success regardless.
  final VoidCallback? onDataChanged;

  const NewPurchaseScreen({
    super.key,
    required this.productRepository,
    required this.inventoryRepository,
    required this.repository,
    required this.userId,
    this.onDataChanged,
  });

  @override
  State<NewPurchaseScreen> createState() => _NewPurchaseScreenState();
}

/// One editable purchase line: product pick + quantity + unit price.
class _PurchaseLine {
  Product? product;

  /// Index into the product's unit chain the quantity/price are quoted
  /// in: 0 is the biggest unit, 1..n the configured smaller units.
  int billedUnitIndex = 0;
  final TextEditingController quantity = TextEditingController();
  final TextEditingController price = TextEditingController();
  final FocusNode quantityFocus = FocusNode();
  final FocusNode priceFocus = FocusNode();

  String? get productId => product?.id;
  String get unit => product?.unit ?? '';

  void dispose() {
    quantity.dispose();
    price.dispose();
    quantityFocus.dispose();
    priceFocus.dispose();
  }
}

/// One validated line ready to post.
class _ReviewLine {
  final _PurchaseLine row;
  final int quantityMilliunits;
  final int unitCostMinorUnits;
  final int unitFactorMilliunits;
  final int totalMinorUnits;

  const _ReviewLine({
    required this.row,
    required this.quantityMilliunits,
    required this.unitCostMinorUnits,
    required this.unitFactorMilliunits,
    required this.totalMinorUnits,
  });
}

class _NewPurchaseScreenState extends State<NewPurchaseScreen> {
  static const _uuid = Uuid();

  /// Purchases no longer ask how they were paid — the form records the
  /// total only and every new purchase is stamped CASH.
  static const _paymentMethod = 'CASH';

  bool _loading = true;
  String? _loadError;
  List<Product> _products = const [];
  List<Store> _stores = const [];

  final List<_PurchaseLine> _lines = [_PurchaseLine()];
  Store? _store;
  final _notesController = TextEditingController();
  String? _purchaseId;
  bool _busy = false;
  String? _error;

  /// Set when the durable-intent recovery check itself fails — the form is
  /// replaced by a blocking retry screen so a new purchase is never posted
  /// while pending state is unknown.
  bool _recoveryFailed = false;

  @override
  void initState() {
    super.initState();
    _loadCatalogues();
    _recoverPending();
  }

  @override
  void dispose() {
    for (final line in _lines) {
      line.dispose();
    }
    _notesController.dispose();
    super.dispose();
  }

  Future<void> _loadCatalogues() async {
    try {
      final results = await Future.wait([
        widget.productRepository.getAllActive(),
        widget.inventoryRepository.getStores(),
      ]);
      if (!mounted) return;
      setState(() {
        _products = results[0] as List<Product>;
        _stores = results[1] as List<Store>;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadError = '$e';
        _loading = false;
      });
    }
  }

  /// Restart-safe recovery, identical to the retired three-step flow: every
  /// purchase intent is durably recorded before submit, so committed
  /// purchases are acknowledged once and dropped, while uncommitted intents
  /// are offered for repost under their ORIGINAL purchase id.
  Future<void> _recoverPending() async {
    DirectPurchaseRecovery recovery;
    try {
      recovery = await widget.repository.recoverPendingPurchases();
    } catch (_) {
      if (mounted) setState(() => _recoveryFailed = true);
      return;
    }
    if (!mounted) return;
    if (recovery.committed.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            recovery.committed.length == 1
                ? 'An earlier purchase was already recorded.'
                : '${recovery.committed.length} earlier purchases were '
                    'already recorded.',
          ),
        ),
      );
      for (final purchase in recovery.committed) {
        try {
          await widget.repository.discardPendingPurchase(purchase.id);
        } catch (_) {
          // A surviving intent self-heals: next recovery reports it again.
        }
      }
    }
    for (final intent in recovery.pending) {
      if (!mounted) return;
      final post = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Unfinished purchase'),
          content: Text(
            'A purchase from an earlier session was never confirmed.\n\n'
            '${_intentSummary(intent)}\n\n'
            'Post it now under the original transaction id?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Discard'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Post now'),
            ),
          ],
        ),
      );
      if (!mounted || post == null) return;
      if (post) {
        try {
          await widget.repository.createPurchase(
            storeId: intent.storeId,
            paymentMethod: intent.paymentMethod,
            lines: intent.lines,
            notes: intent.notes,
            purchaseId: intent.purchaseId,
            userId: intent.userId,
          );
          await widget.repository.discardPendingPurchase(intent.purchaseId);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Purchase posted.')),
            );
          }
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Purchase failed: $e')),
            );
          }
        }
      } else {
        await widget.repository.discardPendingPurchase(intent.purchaseId);
      }
    }
  }

  static String _intentSummary(PendingDirectPurchase intent) {
    var total = 0;
    var totalOk = true;
    for (final line in intent.lines) {
      final t = MoneyUtils.tryLineTotalMinorUnits(
        line.unitCostMinorUnits,
        line.quantityMilliunits,
      );
      if (t == null) {
        totalOk = false;
        break;
      }
      total += t;
    }
    final items = '${intent.lines.length} '
        'item${intent.lines.length == 1 ? '' : 's'}';
    return totalOk ? '$items · ${MoneyUtils.formatBr(total)}' : items;
  }

  void _retryRecovery() {
    setState(() => _recoveryFailed = false);
    _recoverPending();
  }

  Widget _recoveryErrorScaffold() {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Could not check for unfinished purchases.\n'
                  'Please try again before posting anything new.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppDesign.textLo, fontSize: 14),
                ),
                const SizedBox(height: 20),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppDesign.accent,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(18),
                    ),
                  ),
                  onPressed: _retryRecovery,
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ------------------------------------------------------------------
  // Validation — same rules the repository enforces, checked up front so
  // the Post button never enables a doomed write.
  // ------------------------------------------------------------------

  ({List<_ReviewLine> lines, String? invalidReason}) get _review {
    final lines = <_ReviewLine>[];
    String? invalidReason;
    for (final row in _lines) {
      final touched = row.product != null ||
          row.quantity.text.trim().isNotEmpty ||
          row.price.text.trim().isNotEmpty;
      if (!touched) continue;
      void fail(String reason) => invalidReason ??= reason;
      final product = row.product;
      if (product == null) {
        fail('Select a product on every row.');
        continue;
      }
      final qty = MoneyUtils.stringToMilliunits(row.quantity.text.trim());
      if (qty == null || qty <= 0) {
        fail('Enter a quantity greater than zero.');
        continue;
      }
      final price = MoneyUtils.stringToMinorUnits(row.price.text.trim());
      if (price == null || price < 0) {
        fail('Enter a valid unit price.');
        continue;
      }
      final total = MoneyUtils.tryLineTotalMinorUnits(price, qty);
      if (total == null) {
        fail('A line total is too large.');
        continue;
      }
      lines.add(
        _ReviewLine(
          row: row,
          quantityMilliunits: qty,
          unitCostMinorUnits: price,
          unitFactorMilliunits:
              product.unitFactorMilliunitsAt(row.billedUnitIndex),
          totalMinorUnits: total,
        ),
      );
    }
    if (lines.isEmpty && invalidReason == null) {
      invalidReason = 'Add at least one item.';
    }
    return (lines: lines, invalidReason: invalidReason);
  }

  int get _grandTotal {
    var sum = 0;
    for (final l in _review.lines) {
      sum += l.totalMinorUnits;
    }
    return sum;
  }

  bool get _canPost {
    final r = _review;
    return !_busy &&
        !_loading &&
        _loadError == null &&
        _store != null &&
        r.invalidReason == null;
  }

  /// Stable idempotency key for this form session — generated lazily and
  /// reused by every post attempt so a retry converges on one write.
  String get _purchaseKey => _purchaseId ??= _uuid.v4();

  Future<void> _post() async {
    if (!_canPost) return;
    final review = _review;
    final store = _store!;
    final paymentMethod = _paymentMethod;
    final notes = _notesController.text.trim();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.repository.createPurchase(
        storeId: store.id,
        paymentMethod: paymentMethod,
        lines: [
          for (final l in review.lines)
            DirectPurchaseLineInput(
              productId: l.row.productId!,
              // Quantity and unit price are quoted in the unit the
              // operator picked on the row; `unitFactorMilliunits`
              // snapshots that unit's conversion so the repository can
              // post the correct smallest-unit stock quantity.
              quantityMilliunits: l.quantityMilliunits,
              unitCostMinorUnits: l.unitCostMinorUnits,
              unitFactorMilliunits: l.unitFactorMilliunits,
            ),
        ],
        notes: notes.isEmpty ? null : notes,
        purchaseId: _purchaseKey,
        userId: widget.userId,
      );
      widget.onDataChanged?.call();
      // Deliver the success result FIRST — only then is the purchase
      // acknowledged and safe to drop the durable intent.
      if (mounted) Navigator.of(context).pop(true);
      try {
        await widget.repository.discardPendingPurchase(_purchaseKey);
      } catch (_) {
        // A surviving intent self-heals on the next recovery pass.
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$e';
        });
      }
    }
  }

  // ------------------------------------------------------------------
  // Build
  // ------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    if (_recoveryFailed) return _recoveryErrorScaffold();
    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _header(),
            Expanded(child: _body()),
          ],
        ),
      ),
    );
  }

  Widget _header() {
    return Container(
      height: 53,
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          Pressable(
            onTap: _busy ? null : () => Navigator.of(context).maybePop(),
            child: Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppDesign.cardSoft,
                border: Border.all(color: AppDesign.stroke),
              ),
              child: Icon(
                CupertinoIcons.back,
                size: 18,
                color: AppDesign.textLo,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              'New Purchase',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 17,
                fontWeight: FontWeight.w700,
                height: 1.2,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _body() {
    if (_loading) {
      return const Center(child: CupertinoActivityIndicator());
    }
    if (_loadError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Could not load products and stores.\n$_loadError',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppDesign.danger, fontSize: 13),
              ),
              const SizedBox(height: 16),
              GlowButton(
                label: 'Retry',
                height: 44,
                expanded: false,
                onPressed: () {
                  setState(() {
                    _loading = true;
                    _loadError = null;
                  });
                  _loadCatalogues();
                },
              ),
            ],
          ),
        ),
      );
    }
    final review = _review;
    return Column(
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _storeSection(),
                const SizedBox(height: 16),
                _itemsSection(),
                const SizedBox(height: 16),
                _sectionLabel('Notes (optional)'),
                TextField(
                  controller: _notesController,
                  maxLines: 2,
                  style: TextStyle(color: AppDesign.textHi, fontSize: 14),
                  decoration: purchasingInputDecoration('e.g. invoice ref'),
                ),
                const SizedBox(height: 16),
                _totalBox(review.invalidReason),
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    _error!,
                    style: TextStyle(color: AppDesign.danger, fontSize: 13),
                  ),
                ],
              ],
            ),
          ),
        ),
        _postBar(review.invalidReason),
      ],
    );
  }

  Widget _sectionLabel(String text) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(
          text,
          style: TextStyle(
            color: AppDesign.textLo,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
      );

  // -- Receiving store -------------------------------------------------

  Widget _storeSection() {
    final store = _store;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel('Receiving Store'),
        if (_stores.isEmpty)
          PurchasingCard(
            child: Row(
              children: [
                Icon(
                  CupertinoIcons.house,
                  size: 18,
                  color: AppDesign.textFaint,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'No stores yet — add one from Inventory first.',
                    style: TextStyle(color: AppDesign.textLo, fontSize: 13),
                  ),
                ),
              ],
            ),
          )
        else
          Pressable(
            onTap: _busy ? null : _pickStore,
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: 14,
                vertical: 12,
              ),
              decoration: BoxDecoration(
                color: AppDesign.card,
                borderRadius: BorderRadius.circular(AppDesign.radiusCard),
                border: Border.all(color: AppDesign.stroke),
                boxShadow: AppDesign.cardShadow(),
              ),
              child: Row(
                children: [
                  Icon(
                    CupertinoIcons.house,
                    size: 18,
                    color: store == null ? AppDesign.textFaint : AppDesign.accent,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      store?.name ?? 'Select Store',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: store == null
                            ? AppDesign.textFaint
                            : AppDesign.textHi,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Icon(
                    CupertinoIcons.chevron_down,
                    size: 14,
                    color: AppDesign.textLo,
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Future<void> _pickStore() async {
    final picked = await showCupertinoModalPopup<Store>(
      context: context,
      builder: (_) => _StorePickerSheet(stores: _stores, selected: _store),
    );
    if (picked == null || !mounted) return;
    setState(() => _store = picked);
  }

  // -- Items ------------------------------------------------------------

  Widget _itemsSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel('Items'),
        if (_products.isEmpty)
          PurchasingCard(
            child: Text(
              'No active products in the catalogue yet.',
              style: TextStyle(color: AppDesign.textLo, fontSize: 13),
            ),
          )
        else ...[
          // The fixed-width columns exceed narrow phones — the row block
          // scrolls horizontally, same as the retired items step.
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _columnLabels(),
                const SizedBox(height: 8),
                for (var i = 0; i < _lines.length; i++) ...[
                  _lineRow(_lines[i]),
                  const SizedBox(height: 8),
                ],
              ],
            ),
          ),
          _addItemButton(),
        ],
      ],
    );
  }

  Widget _columnLabels() {
    Widget label(String text, {bool center = false, bool right = false}) {
      return SizedBox(
        width: center || right ? null : _itemWidth,
        child: Text(
          text,
          textAlign: center
              ? TextAlign.center
              : right
                  ? TextAlign.right
                  : TextAlign.left,
          style: TextStyle(
            color: AppDesign.textLo,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
      );
    }

    return SizedBox(
      height: 32,
      child: Row(
        children: [
          label('Item'),
          const SizedBox(width: _itemQtyGap),
          SizedBox(width: _qtyWidth, child: label('Quantity', center: true)),
          const SizedBox(width: _qtyPriceGap),
          SizedBox(width: _priceWidth, child: label('Unit Price', right: true)),
          const SizedBox(width: _totalGap),
          SizedBox(width: _totalWidth, child: label('Total', right: true)),
        ],
      ),
    );
  }

  static const double _itemWidth = 168;
  static const double _qtyWidth = 64;
  static const double _priceWidth = 86;
  static const double _totalWidth = 96;
  static const double _fieldHeight = 32;
  static const double _itemQtyGap = 5;
  static const double _qtyPriceGap = 8;
  static const double _totalGap = 22;
  static const double _addButtonWidth = 316;
  static const double _addButtonHeight = 36;
  static const double _inputRadius = 10;
  static const double _buttonRadius = 18;

  int? _rowTotal(_PurchaseLine row) {
    final product = row.product;
    if (product == null) return null;
    final qty = MoneyUtils.stringToMilliunits(row.quantity.text.trim());
    final price = MoneyUtils.stringToMinorUnits(row.price.text.trim());
    if (qty == null || qty <= 0 || price == null || price < 0) return null;
    return MoneyUtils.tryLineTotalMinorUnits(price, qty);
  }

  Widget _lineRow(_PurchaseLine row) {
    final total = _rowTotal(row);
    return SizedBox(
      height: _fieldHeight,
      child: Row(
        children: [
          _itemField(row),
          const SizedBox(width: _itemQtyGap),
          _quantityField(row),
          const SizedBox(width: _qtyPriceGap),
          _priceField(row),
          const SizedBox(width: _totalGap),
          SizedBox(
            width: _totalWidth,
            child: total == null
                ? null
                : Text(
                    MoneyUtils.formatBr(total),
                    textAlign: TextAlign.right,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: AppDesign.textHi,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _fieldShell({required double width, required Widget child}) {
    return Container(
      width: width,
      height: _fieldHeight,
      decoration: BoxDecoration(
        color: AppDesign.cardSoft,
        borderRadius: BorderRadius.circular(_inputRadius),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10),
      alignment: Alignment.centerLeft,
      child: child,
    );
  }

  Widget _itemField(_PurchaseLine row) {
    final product = row.product;
    final multiUnit = product != null && product.unitOptionCount > 1;
    return _fieldShell(
      width: _itemWidth,
      child: Row(
        children: [
          Expanded(
            child: Pressable(
              onTap: _busy ? null : () => _pickProduct(row),
              child: Text(
                product == null
                    ? 'Select Item'
                    : multiUnit
                        ? product.name
                        : product.unit.isEmpty
                            ? product.name
                            : '${product.name} · ${product.unit}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: product == null
                      ? AppDesign.textFaint
                      : AppDesign.textHi,
                  fontSize: 13,
                  height: 1.2,
                ),
              ),
            ),
          ),
          if (multiUnit) ...[
            const SizedBox(width: 6),
            Pressable(
              onTap: _busy ? null : () => _pickUnit(row),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: AppDesign.card,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: AppDesign.stroke),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      product.unitLabelAt(row.billedUnitIndex),
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 3),
                    Icon(
                      CupertinoIcons.chevron_down,
                      size: 10,
                      color: AppDesign.textFaint,
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(width: 6),
          Pressable(
            onTap: _busy ? null : () => _pickProduct(row),
            child: Icon(
              CupertinoIcons.chevron_down,
              size: 12,
              color: AppDesign.textFaint,
            ),
          ),
        ],
      ),
    );
  }

  Widget _quantityField(_PurchaseLine row) {
    return _fieldShell(
      width: _qtyWidth,
      child: TextField(
        controller: row.quantity,
        focusNode: row.quantityFocus,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        textAlign: TextAlign.center,
        textAlignVertical: TextAlignVertical.center,
        style: TextStyle(
          color: AppDesign.textHi,
          fontSize: 13,
          height: 1.2,
        ),
        decoration: InputDecoration.collapsed(
          hintText: '0.0',
          hintStyle: TextStyle(
            color: AppDesign.textFaint,
            fontSize: 13,
            height: 1.2,
          ),
        ),
        onChanged: (_) => setState(() {}),
      ),
    );
  }

  Widget _priceField(_PurchaseLine row) {
    return _fieldShell(
      width: _priceWidth,
      child: TextField(
        controller: row.price,
        focusNode: row.priceFocus,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        textAlign: TextAlign.right,
        textAlignVertical: TextAlignVertical.center,
        style: TextStyle(
          color: AppDesign.textHi,
          fontSize: 13,
          height: 1.2,
        ),
        decoration: InputDecoration.collapsed(
          hintText: 'Price',
          hintStyle: TextStyle(
            color: AppDesign.textFaint,
            fontSize: 13,
            height: 1.2,
          ),
        ),
        onChanged: (_) => setState(() {}),
      ),
    );
  }

  void _addLine() => setState(() => _lines.add(_PurchaseLine()));

  Future<void> _pickProduct(_PurchaseLine row) async {
    final product = await showCupertinoModalPopup<Product>(
      context: context,
      builder: (_) => _ProductPickerSheet(products: _products),
    );
    if (product == null || !mounted) return;
    setState(() {
      row.product = product;
      row.billedUnitIndex = 0;
    });
  }

  /// Unit picker for multi-unit products: the quantity and unit price on
  /// the row are quoted per the selected unit.
  Future<void> _pickUnit(_PurchaseLine row) async {
    final product = row.product;
    if (product == null || product.unitOptionCount <= 1) return;
    final picked = await showCupertinoModalPopup<int>(
      context: context,
      builder: (_) => _UnitPickerSheet(product: product),
    );
    if (picked == null || !mounted) return;
    setState(() => row.billedUnitIndex = picked);
  }

  Widget _addItemButton() {
    return Pressable(
      onTap: _busy ? null : _addLine,
      child: Container(
        width: _addButtonWidth,
        height: _addButtonHeight,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(_buttonRadius),
          border: Border.all(color: AppDesign.accent),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(CupertinoIcons.add, size: 14, color: AppDesign.accent),
            const SizedBox(width: 8),
            Text(
              'Add Item',
              style: TextStyle(
                color: AppDesign.accent,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // -- Total + post ------------------------------------------------------

  Widget _totalBox(String? invalidReason) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: AppDesign.cardSoft,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: Row(
        children: [
          Text(
            'Total',
            style: TextStyle(
              color: AppDesign.textHi,
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
          const Spacer(),
          Text(
            MoneyUtils.formatBr(_grandTotal),
            style: TextStyle(
              color: AppDesign.success,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }

  Widget _postBar(String? invalidReason) {
    final enabled = _canPost;
    final hint = invalidReason ??
        (_store == null ? 'Select a receiving store.' : null);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hint != null && !enabled)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  hint,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppDesign.textLo, fontSize: 12),
                ),
              ),
            SizedBox(
              width: double.infinity,
              height: 46,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: AppDesign.accent,
                  disabledBackgroundColor: AppDesign.cardSoft,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18),
                  ),
                ),
                onPressed: enabled ? _post : null,
                child: _busy
                    ? const CupertinoActivityIndicator()
                    : Text(
                        'Post Purchase',
                        style: TextStyle(
                          color: enabled ? AppDesign.onBlue : AppDesign.textFaint,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Store picker bottom sheet — same chrome as the product picker.
class _StorePickerSheet extends StatelessWidget {
  final List<Store> stores;
  final Store? selected;

  const _StorePickerSheet({required this.stores, this.selected});

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final height = (media.size.height * 0.5).clamp(200.0, 420.0);
    return Align(
      alignment: Alignment.bottomCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Container(
          height: height,
          decoration: BoxDecoration(
            color: AppDesign.card,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          ),
          child: Material(
            type: MaterialType.transparency,
            child: SafeArea(
              top: false,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
                    child: Text(
                      'Receiving Store',
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Expanded(
                    child: ListView.separated(
                      padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
                      itemCount: stores.length,
                      separatorBuilder: (_, _) => Divider(
                        height: 1,
                        color: AppDesign.stroke,
                      ),
                      itemBuilder: (context, i) {
                        final store = stores[i];
                        final isSelected = selected?.id == store.id;
                        return InkWell(
                          onTap: () => Navigator.of(context).pop(store),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 12,
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  CupertinoIcons.house,
                                  size: 18,
                                  color: isSelected
                                      ? AppDesign.accent
                                      : AppDesign.textLo,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    store.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: AppDesign.textHi,
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                if (isSelected)
                                  Icon(
                                    CupertinoIcons.checkmark,
                                    size: 16,
                                    color: AppDesign.accent,
                                  ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Searchable catalogue picker shown as a bottom sheet — same chrome as the
/// retired Purchase Items step.
class _ProductPickerSheet extends StatefulWidget {
  final List<Product> products;

  const _ProductPickerSheet({required this.products});

  @override
  State<_ProductPickerSheet> createState() => _ProductPickerSheetState();
}

class _ProductPickerSheetState extends State<_ProductPickerSheet> {
  final _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<Product> get _filtered {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return widget.products;
    return widget.products
        .where(
          (p) =>
              p.name.toLowerCase().contains(q) ||
              p.code.toLowerCase().contains(q),
        )
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final height = (media.size.height * 0.6).clamp(280.0, 480.0);
    final results = _filtered;
    return Align(
      alignment: Alignment.bottomCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Container(
          height: height,
          decoration: BoxDecoration(
            color: AppDesign.card,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          ),
          child: Material(
            type: MaterialType.transparency,
            child: SafeArea(
              top: false,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
                    child: Container(
                      height: 36,
                      decoration: BoxDecoration(
                        color: AppDesign.cardSoft,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      alignment: Alignment.centerLeft,
                      child: TextField(
                        key: const Key('product_picker_search'),
                        controller: _search,
                        autofocus: true,
                        style: TextStyle(
                          color: AppDesign.textHi,
                          fontSize: 13,
                        ),
                        decoration: InputDecoration.collapsed(
                          hintText: 'Search products',
                          hintStyle: TextStyle(
                            color: AppDesign.textFaint,
                            fontSize: 13,
                          ),
                        ),
                        onChanged: (v) => setState(() => _query = v),
                      ),
                    ),
                  ),
                  Expanded(
                    child: results.isEmpty
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(24),
                              child: Text(
                                widget.products.isEmpty
                                    ? 'No products available'
                                    : 'No matching products',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: AppDesign.textLo,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
                            itemCount: results.length,
                            separatorBuilder: (_, _) => Divider(
                              height: 1,
                              color: AppDesign.stroke,
                            ),
                            itemBuilder: (context, i) {
                              final p = results[i];
                              return InkWell(
                                onTap: () => Navigator.of(context).pop(p),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 10,
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              p.name,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: AppDesign.textHi,
                                                fontSize: 14,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              [
                                                if (p.unit.isNotEmpty) p.unit,
                                                if (p.code.isNotEmpty) p.code,
                                              ].join(' · '),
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
                                      Icon(
                                        CupertinoIcons.chevron_right,
                                        size: 14,
                                        color: AppDesign.textFaint,
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Unit picker for a multi-unit product line: returns the chain index
/// the quantity and unit price should be quoted in.
class _UnitPickerSheet extends StatelessWidget {
  final Product product;

  const _UnitPickerSheet({required this.product});

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.bottomCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Container(
          decoration: BoxDecoration(
            color: AppDesign.card,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          ),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
                  child: Text(
                    'Purchase unit — ${product.name}',
                    style: TextStyle(
                      color: AppDesign.textHi,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                for (var i = 0; i < product.unitOptionCount; i++)
                  ListTile(
                    dense: true,
                    title: Text(
                      product.unitLabelAt(i),
                      style: TextStyle(color: AppDesign.textHi, fontSize: 14),
                    ),
                    subtitle: i == 0
                        ? null
                        : Text(
                            '1 ${product.parentUnitLabelAt(i)} = '
                            '${MoneyUtils.milliunitsToString(product.packUnits[i - 1].factorMilliunits)} '
                            '${product.unitLabelAt(i)}',
                            style: TextStyle(
                              color: AppDesign.textLo,
                              fontSize: 12,
                            ),
                          ),
                    onTap: () => Navigator.of(context).pop(i),
                  ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
