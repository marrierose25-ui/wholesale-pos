import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:uuid/uuid.dart';

import '../../core/theme/app_design.dart';
import 'purchasing_common.dart';
import '../../core/utils/date_formatter.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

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

  /// Round 4 G1: when given, the form edits THIS purchase instead of
  /// posting a new one — title "Edit purchase", save button "Save
  /// changes", lines prefilled, save through [DirectPurchaseRepository
  /// .editPurchase] (expectedEditCount rides on [editing.editCount]).
  final DirectPurchase? editing;

  const NewPurchaseScreen({
    super.key,
    required this.productRepository,
    required this.inventoryRepository,
    required this.repository,
    required this.userId,
    this.onDataChanged,
    this.editing,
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

  /// True once the cashier types into the price field: auto-fill never
  /// overwrites a hand-entered price.
  bool priceEdited = false;

  /// Last purchase cost per ONE smallest unit (cost_mm) fetched for the
  /// current [product]; null means "no history" (or not fetched yet) and
  /// the bought price is the fallback.
  int? costMmPerSmallestUnit;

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

  bool get _editing => widget.editing != null;

  @override
  void initState() {
    super.initState();
    _loadCatalogues();
    // An edit rewrites an existing purchase through editPurchase — there is
    // no new durable intent to recover.
    if (!_editing) _recoverPending();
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
      if (_editing) _prefillEditing();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadError = friendlyError(e);
        _loading = false;
      });
    }
  }

  /// G1 edit mode: prefill the store, notes and item rows from the purchase
  /// being corrected. Each line's billed unit is resolved back to its
  /// chain index; a line whose product left the catalogue is dropped (the
  /// repository refuses the edit for unknown products anyway).
  void _prefillEditing() {
    final editing = widget.editing!;
    final store = _stores.where((s) => s.id == editing.storeId).firstOrNull;
    final byId = {for (final p in _products) p.id: p};
    final prefilled = <_PurchaseLine>[];
    for (final line in editing.lines) {
      final product = byId[line.productId];
      if (product == null) continue;
      final row = _PurchaseLine()
        ..product = product
        ..quantity.text = MoneyUtils.milliunitsToString(line.quantityMilliunits)
        ..price.text = MoneyUtils.minorUnitsToString(line.unitCostMinorUnits)
        ..priceEdited = true;
      final factor = line.unitFactorMilliunits;
      for (var i = 0; i <= product.packUnits.length; i++) {
        if (factor == null || product.unitFactorMilliunitsAt(i) == factor) {
          row.billedUnitIndex = i;
          break;
        }
      }
      prefilled.add(row);
    }
    setState(() {
      _store = store ?? _stores.firstOrNull;
      _notesController.text = (editing.notes ?? '').trim();
      if (prefilled.isNotEmpty) {
        for (final l in _lines) {
          l.dispose();
        }
        _lines
          ..clear()
          ..addAll(prefilled);
      }
    });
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
      await showResult(
        context,
        ok: true,
        title: 'Already recorded',
        detail: recovery.committed.length == 1
            ? 'An earlier purchase was already recorded.'
            : '${recovery.committed.length} earlier purchases were '
                  'already recorded.',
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
            await showResult(context, ok: true, title: 'Purchase saved');
          }
        } catch (e) {
          if (mounted) {
            await showResult(
              context,
              ok: false,
              title: 'Purchase not saved',
              detail: friendlyError(e),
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
      if (_editing) {
        // Round 4 G1: the correction commits in one transaction on the
        // repository — stock deltas, average cost, replaced lines, the
        // revision and the workers' pay adjustment.
        await widget.repository.editPurchase(
          purchaseId: widget.editing!.id,
          lines: [
            for (final l in review.lines)
              DirectPurchaseLineInput(
                productId: l.row.productId!,
                quantityMilliunits: l.quantityMilliunits,
                unitCostMinorUnits: l.unitCostMinorUnits,
                unitFactorMilliunits: l.unitFactorMilliunits,
              ),
          ],
          storeId: store.id,
          notes: notes.isEmpty ? null : notes,
          expectedEditCount: widget.editing!.editCount,
          userId: widget.userId,
        );
        widget.onDataChanged?.call();
        if (mounted) {
          await showResult(
            context,
            ok: true,
            title: 'Purchase updated',
            detail: '${review.lines.length} item'
                '${review.lines.length == 1 ? '' : 's'} · '
                '${MoneyUtils.formatBr(review.lines.fold<int>(0, (s, l) => s + l.totalMinorUnits))}',
          );
        }
        if (mounted) Navigator.of(context).pop(true);
        return;
      }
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
      if (mounted) {
        await showResult(
          context,
          ok: true,
          title: 'Purchase saved',
          detail: '${review.lines.length} item'
              '${review.lines.length == 1 ? '' : 's'} · '
              '${MoneyUtils.formatBr(review.lines.fold<int>(0, (s, l) => s + l.totalMinorUnits))}',
        );
      }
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
          _error = friendlyError(e);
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
    return SizedBox(
      width: double.infinity,
      child: AppTopBar(
        title: _editing ? 'Edit purchase' : 'New Purchase',
        onBack: () {
          if (_busy) return;
          Navigator.of(context).maybePop();
        },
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
    final hint = review.invalidReason ??
        (_store == null ? 'Select a receiving store.' : null);
    final count = review.lines.length;
    return EditorLayout(
      main: [
        KitCard(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
          child: LayoutBuilder(
            builder: (context, c) {
              final notes = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _sectionLabel('Notes (optional)'),
                  TextField(
                    key: const ValueKey('purchase_notes'),
                    controller: _notesController,
                    maxLines: 1,
                    style: TextStyle(color: AppDesign.textHi, fontSize: 14),
                    decoration: purchasingInputDecoration('e.g. invoice ref'),
                  ),
                ],
              );
              final date = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _sectionLabel('Date'),
                  Container(
                    height: 46,
                    alignment: Alignment.centerLeft,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: AppDesign.cardSoft,
                      borderRadius: BorderRadius.circular(AppDesign.radiusCard),
                    ),
                    child: Text(
                      formatAddisDate(DateTime.now()),
                      style: TextStyle(color: AppDesign.textHi, fontSize: 14),
                    ),
                  ),
                ],
              );
              if (c.maxWidth < 640) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _storeSection(),
                    const SizedBox(height: 12),
                    notes,
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(flex: 3, child: _storeSection()),
                  const SizedBox(width: 12),
                  Expanded(flex: 2, child: date),
                  const SizedBox(width: 12),
                  Expanded(flex: 3, child: notes),
                ],
              );
            },
          ),
        ),
        KitCard(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
          child: _itemsSection(),
        ),
        // Phone users do not get the side summary card, so the reason the
        // post button is disabled must live in the main column too.
        if (hint != null && !_canPost)
          Text(hint, style: TextStyle(color: AppDesign.textLo, fontSize: 12)),
        if (_error != null)
          Text(
            _error!,
            style: TextStyle(color: AppDesign.danger, fontSize: 13),
          ),
      ],
      side: [
        KitCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SummaryRow('Items', '$count'),
              const SizedBox(height: 10),
              SummaryRow(
                'Total',
                MoneyUtils.formatBr(_grandTotal),
                tone: SummaryTone.green,
                big: true,
              ),
              if (hint != null && !_canPost) ...[
                const SizedBox(height: 10),
                Text(
                  hint,
                  style: TextStyle(color: AppDesign.textLo, fontSize: 12),
                ),
              ],
              const SizedBox(height: 14),
              _postButton(),
            ],
          ),
        ),
      ],
      bottomBar: EditorBottomBar(
        caption: '$count item${count == 1 ? '' : 's'}',
        value: MoneyUtils.formatBr(_grandTotal),
        button: _postButton(),
      ),
    );
  }

  Widget _postButton() => BusyButton(
    key: const ValueKey('purchase_post'),
    label: _editing ? 'Save changes' : 'Post purchase',
    big: true,
    onPressed: _canPost ? _post : null,
  );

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
          Builder(
            builder: (anchorContext) => Pressable(
              onTap: _busy ? null : () => _pickStore(anchorContext),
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
          ),
      ],
    );
  }

  Future<void> _pickStore(BuildContext anchorContext) async {
    final picked = await showAnchoredPanel<Store>(
      context: anchorContext,
      panelBuilder: (context, close) => AnchoredOptionsPanel<Store>(
        options: [
          for (final s in _stores)
            AnchoredOption(
              value: s,
              title: s.name,
              selected: _store?.id == s.id,
            ),
        ],
        close: close,
      ),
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
            child: Builder(
              builder: (anchorContext) => Pressable(
                onTap: _busy
                    ? null
                    : () => _pickProduct(row, anchorContext),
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
          ),
          if (multiUnit) ...[
            const SizedBox(width: 6),
            Builder(
              builder: (anchorContext) => Pressable(
                onTap: _busy ? null : () => _pickUnit(row, anchorContext),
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
            ),
          ],
          const SizedBox(width: 6),
          Builder(
            builder: (anchorContext) => Pressable(
              onTap: _busy
                  ? null
                  : () => _pickProduct(row, anchorContext),
              child: Icon(
                CupertinoIcons.chevron_down,
                size: 12,
                color: AppDesign.textFaint,
              ),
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
        onChanged: (_) {
          row.priceEdited = true;
          setState(() {});
        },
      ),
    );
  }

  void _addLine() => setState(() => _lines.add(_PurchaseLine()));

  Future<void> _pickProduct(
    _PurchaseLine row,
    BuildContext anchorContext,
  ) async {
    final product = await showAnchoredPanel<Product>(
      context: anchorContext,
      width: 300,
      panelBuilder: (context, close) => _ProductPickerPanel(
        products: _products,
        close: close,
      ),
    );
    if (product == null || !mounted) return;
    // Re-picking the product already on the row is a no-op: billed unit,
    // price and priceEdited all stay exactly as they are.
    if (row.product?.id == product.id) return;
    setState(() {
      row.product = product;
      row.billedUnitIndex = 0;
      // A different product starts a fresh price: the cashier's typed
      // price belonged to the old item and must not carry over.
      row.priceEdited = false;
      row.costMmPerSmallestUnit = null;
      _applyAutoPrice(row);
    });
    await _refreshLastCost(row, product);
  }

  /// Fills [row.price] from the last purchase cost (cost_mm per smallest
  /// unit) converted to the row's billed unit, falling back to the
  /// product's bought price when there is no purchase history. Never
  /// overwrites a price the user typed.
  void _applyAutoPrice(_PurchaseLine row) {
    final product = row.product;
    if (product == null || row.priceEdited) return;
    final costMm = row.costMmPerSmallestUnit ??
        CostMath.costMmFromBilled(
          product.boughtPriceMinorUnits,
          product.unitFactorMilliunitsAt(0),
        );
    row.price.text = MoneyUtils.minorUnitsToString(
      CostMath.priceForUnitMinor(
        costMm,
        product.unitFactorMilliunitsAt(row.billedUnitIndex),
      ),
    );
  }

  /// Fetches the last purchase cost for [product] and re-fills the row.
  /// The row may have changed while the request was in flight — apply
  /// only when it still shows the same product.
  Future<void> _refreshLastCost(_PurchaseLine row, Product product) async {
    int? costMm;
    try {
      costMm = await widget.repository.lastUnitCostPerSmallestUnitMm(
        product.id,
      );
    } catch (_) {
      costMm = null;
    }
    if (!mounted || row.product?.id != product.id) return;
    setState(() {
      row.costMmPerSmallestUnit = costMm;
      _applyAutoPrice(row);
    });
  }

  /// Unit picker for multi-unit products: the quantity and unit price on
  /// the row are quoted per the selected unit.
  Future<void> _pickUnit(_PurchaseLine row, BuildContext anchorContext) async {
    final product = row.product;
    if (product == null || product.unitOptionCount <= 1) return;
    final picked = await showAnchoredPanel<int>(
      context: anchorContext,
      width: 230,
      panelBuilder: (context, close) => AnchoredOptionsPanel<int>(
        options: [
          for (var i = 0; i < product.unitOptionCount; i++)
            AnchoredOption(
              value: i,
              title: product.unitLabelAt(i),
              subtitle: i == 0
                  ? null
                  : '1 ${product.parentUnitLabelAt(i)} = '
                      '${MoneyUtils.milliunitsToString(product.packUnits[i - 1].factorMilliunits)} '
                      '${product.unitLabelAt(i)}',
              selected: row.billedUnitIndex == i,
            ),
        ],
        close: close,
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      row.billedUnitIndex = picked;
      _applyAutoPrice(row);
    });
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
}

/// Searchable catalogue picker shown as a compact anchored dropdown.
class _ProductPickerPanel extends StatefulWidget {
  final List<Product> products;
  final void Function(Product? product) close;

  const _ProductPickerPanel({required this.products, required this.close});

  @override
  State<_ProductPickerPanel> createState() => _ProductPickerPanelState();
}

class _ProductPickerPanelState extends State<_ProductPickerPanel> {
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
    final results = _filtered;
    return SizedBox(
      height: 300,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
            child: Container(
              height: 32,
              decoration: BoxDecoration(
                color: AppDesign.cardSoft,
                borderRadius: BorderRadius.circular(8),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              alignment: Alignment.centerLeft,
              child: TextField(
                key: const Key('product_picker_search'),
                controller: _search,
                autofocus: true,
                style: TextStyle(color: AppDesign.textHi, fontSize: 13),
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
                      padding: const EdgeInsets.all(16),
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
                    padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                    itemCount: results.length,
                    separatorBuilder: (_, _) => Divider(
                      height: 1,
                      color: AppDesign.stroke,
                    ),
                    itemBuilder: (context, i) {
                      final p = results[i];
                      return InkWell(
                        onTap: () => widget.close(p),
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
    );
  }
}
