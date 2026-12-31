import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:uuid/uuid.dart';

import '../../core/theme/app_design.dart';
import '../../core/utils/date_formatter.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'package:wholesale_pos_app/core/pickers/pickers.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import '../../core/requests/requests.dart';

/// New Purchase — the single-screen direct-purchase form behind the
/// Purchased tab's "+" button.
///
/// The same page as the POS cart: receiving store and note, the items table
/// (unit / quantity / unit price / live total) filled from the search row,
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

  /// When given, the form edits THIS purchase instead of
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
  _PurchaseLine(this.product);

  final Product product;

  /// Index into the product's unit chain the quantity/price are quoted
  /// in: 0 is the biggest unit, 1..n the configured smaller units.
  int billedUnitIndex = 0;
  final TextEditingController quantity = TextEditingController();
  final TextEditingController price = TextEditingController();
  final FocusNode quantityFocus = FocusNode();

  /// True once the cashier types into the price field: auto-fill never
  /// overwrites a hand-entered price.
  bool priceEdited = false;

  /// Last purchase cost per ONE smallest unit (cost_mm) fetched for
  /// [product]; null means "no history" (or not fetched yet) and
  /// the bought price is the fallback.
  int? costMmPerSmallestUnit;

  void dispose() {
    quantity.dispose();
    price.dispose();
    quantityFocus.dispose();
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

  /// Stock by product id, for the "in this store" line; null until read.
  Map<String, InventoryItem>? _stock;

  final List<_PurchaseLine> _lines = [];
  Store? _store;
  final _notesController = TextEditingController();
  final _searchFocus = FocusNode();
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
    _loadStock();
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
    _searchFocus.dispose();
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

  /// Only information: without it the rows show the item code instead.
  Future<void> _loadStock() async {
    try {
      final items = await widget.inventoryRepository.getInventory();
      if (!mounted) return;
      setState(() => _stock = {for (final i in items) i.product.id: i});
    } catch (_) {
      // The purchase itself does not depend on it.
    }
  }

  /// G1 edit mode: prefill the store, notes and item rows from the purchase
  /// being corrected. Each line's billed unit is resolved back to its
  /// chain index. A line whose product is switched off blocks the edit:
  /// leaving it out would save as a removal and take its stock out.
  void _prefillEditing() {
    final editing = widget.editing!;
    final store = _stores.where((s) => s.id == editing.storeId).firstOrNull;
    final byId = {for (final p in _products) p.id: p};
    final prefilled = <_PurchaseLine>[];
    for (final line in editing.lines) {
      final product = byId[line.productId];
      if (product == null) {
        for (final row in prefilled) {
          row.dispose();
        }
        setState(
          () => _loadError =
              '${line.productName} is switched off, so this purchase can not '
              'be edited. Turn the item on again first.',
        );
        return;
      }
      final row = _PurchaseLine(product)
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
      _lines.addAll(prefilled);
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
      void fail(String reason) => invalidReason ??= reason;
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
              row.product.unitFactorMilliunitsAt(row.billedUnitIndex),
          totalMinorUnits: total,
        ),
      );
    }
    if (lines.isEmpty && invalidReason == null) {
      invalidReason = 'Add at least one item.';
    }
    return (lines: lines, invalidReason: invalidReason);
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
        // The correction commits in one transaction on the
        // repository — stock deltas, average cost, replaced lines, the
        // revision and the workers' pay adjustment.
        await widget.repository.editPurchase(
          purchaseId: widget.editing!.id,
          lines: [
            for (final l in review.lines)
              DirectPurchaseLineInput(
                productId: l.row.product.id,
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
              productId: l.row.product.id,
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
      final edited = widget.editing;
      if (edited != null &&
          mounted &&
          await offerToAsk(
            context,
            e,
            action: 'purchase_lower',
            targetId: edited.id,
            wanted: purchaseEditBody(
              purchaseId: edited.id,
              lines: [
                for (final l in review.lines)
                  DirectPurchaseLineInput(
                    productId: l.row.product.id,
                    quantityMilliunits: l.quantityMilliunits,
                    unitCostMinorUnits: l.unitCostMinorUnits,
                    unitFactorMilliunits: l.unitFactorMilliunits,
                  ),
              ],
              storeId: store.id,
              notes: notes.isEmpty ? null : notes,
              expectedEditCount: edited.editCount,
            ),
            line: 'Make a purchase smaller',
            userId: widget.userId,
          )) {
        if (mounted) Navigator.of(context).pop(false);
        return;
      }
      if (mounted) {
        setState(() {
          _busy = false;
          _error = friendlyError(e);
        });
      }
    }
  }

  // ------------------------------------------------------------------
  // Build — the POS cart layout: store card, items table with the search
  // row last, right-hand summary, phone bottom bar.
  // ------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    if (_recoveryFailed) return _recoveryErrorScaffold();
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: _editing ? 'Edit purchase' : 'New purchase',
        onBack: () {
          if (_busy) return;
          Navigator.of(context).maybePop();
        },
        actions: [
          TopBarPill(
            icon: CupertinoIcons.calendar,
            label: formatAddisDate(
              widget.editing?.purchasedAt ?? DateTime.now(),
            ),
          ),
        ],
      ),
      body: AppBackground(child: _body()),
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
                _loadError!,
                textAlign: TextAlign.center,
                style: TextStyle(color: AppDesign.amountRed, fontSize: 13),
              ),
              const SizedBox(height: 12),
              TextButton(
                onPressed: () {
                  setState(() {
                    _loading = true;
                    _loadError = null;
                  });
                  _loadCatalogues();
                },
                child: const Text('Retry'),
              ),
            ],
          ),
        ),
      );
    }
    final empty = _stores.isEmpty
        ? 'No stores yet — add one from Inventory first.'
        : _products.isEmpty
        ? 'No active products in the catalogue yet.'
        : null;
    if (empty != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            empty,
            textAlign: TextAlign.center,
            style: TextStyle(color: AppDesign.textMuted, fontSize: 14),
          ),
        ),
      );
    }
    final review = _review;
    final hint = _canPost || _busy
        ? null
        : review.invalidReason ??
              (_store == null ? 'Choose the receiving store.' : null);
    final total = review.lines.fold<int>(0, (s, l) => s + l.totalMinorUnits);
    final count = _lines.length;
    Widget note(String text, Color color) => Text(
      text,
      style: TextStyle(
        color: color,
        fontSize: 12,
        fontFamily: AppDesign.fontBody,
      ),
    );
    return EditorLayout(
      main: [
        _topCard(),
        _itemsCard(),
        // Phone users do not get the side summary card, so the reason the
        // post button is disabled must live in the main column too.
        if (hint != null) note(hint, AppDesign.amountAmber),
        if (_error != null) note(_error!, AppDesign.amountRed),
      ],
      side: [
        KitCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SummaryRow('Items', '$count'),
              SummaryRow('Items total', formatMoney(total), bold: true),
              const KitDivider(),
              SummaryRow(
                'Total',
                MoneyUtils.formatBr(total),
                big: true,
                tone: SummaryTone.green,
              ),
            ],
          ),
        ),
        _postButton(big: true),
        if (!_editing)
          BusyButton(
            label: 'Clear purchase',
            style: BusyButtonStyle.outline,
            onPressed: _lines.isEmpty || _busy ? null : _confirmClear,
          ),
      ],
      bottomBar: PhoneEntryBar(
        count: count,
        totalMinorUnits: total,
        search: _searchFocus,
        child: EditorBottomBar(
          caption: '$count ${count == 1 ? 'item' : 'items'}',
          value: MoneyUtils.formatBr(total),
          button: _postButton(),
        ),
      ),
    );
  }

  Widget _postButton({bool big = false}) => BusyButton(
    key: const ValueKey('purchase_post'),
    label: _editing ? 'Save changes' : 'Post purchase',
    big: big,
    onPressed: _canPost ? _post : null,
  );

  Future<void> _confirmClear() async {
    final ok = await confirmAction(
      context,
      title: 'Clear this purchase?',
      confirmLabel: 'Clear purchase',
      danger: true,
    );
    if (!ok || !mounted) return;
    final dropped = List<_PurchaseLine>.of(_lines);
    setState(_lines.clear);
    for (final line in dropped) {
      line.dispose();
    }
  }

  Widget _topCard() {
    final store = KitSelect<String>(
      key: const Key('purchase_store_select'),
      value: _store?.id,
      hint: 'Choose store',
      height: 46,
      options: [for (final s in _stores) KitOption(s.id, s.name)],
      onChanged: _busy
          ? null
          : (id) => setState(
              () => _store = _stores.firstWhere((s) => s.id == id),
            ),
    );
    final notes = KitTextField(
      fieldKey: const ValueKey('purchase_notes'),
      controller: _notesController,
      hint: 'e.g. invoice number',
      height: 46,
    );
    Widget labelled(String label, Widget field) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [KitLabel(label), field],
    );
    return KitCard(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final storeField = labelled('Receiving store', store);
          final notesField = labelled('Note (optional)', notes);
          if (constraints.maxWidth < 520) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [storeField, const SizedBox(height: 12), notesField],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: 3, child: storeField),
              const SizedBox(width: 14),
              Expanded(flex: 2, child: notesField),
            ],
          );
        },
      ),
    );
  }

  // -- Items ------------------------------------------------------------

  Future<List<ItemSearchResult<Product>>> _searchItems(String query) async {
    final q = query.toLowerCase();
    return [
      for (final p
          in _products
              .where(
                (p) =>
                    p.name.toLowerCase().contains(q) ||
                    p.code.toLowerCase().contains(q),
              )
              .take(30))
        ItemSearchResult(
          value: p,
          title: p.name,
          subtitle: [
            if (p.code.isNotEmpty) p.code,
            _stockText(p) ?? p.unit,
          ].join(' · '),
          trailing: formatMoney(p.boughtPriceMinorUnits),
        ),
    ];
  }

  /// "12 kuntal in Main Store" for the receiving store, or null while no
  /// store is chosen or the stock could not be read.
  String? _stockText(Product product) {
    final store = _store;
    final stock = _stock;
    if (store == null || stock == null) return null;
    final onHand = stock[product.id]?.stockFor(store.id)?.onHandMilliunits ?? 0;
    return '${product.formatStockBreakdown(onHand)} in ${store.name}';
  }

  /// Search pick: a new row on the product's biggest unit that has no row
  /// yet, with its last purchase price; focus moves to that row's Qty cell.
  Future<void> _addProduct(Product product) async {
    if (_busy) return;
    final used = {
      for (final line in _lines)
        if (line.product.id == product.id) line.billedUnitIndex,
    };
    final row = _PurchaseLine(product);
    for (var i = 0; i < product.unitOptionCount; i++) {
      if (!used.contains(i)) {
        row.billedUnitIndex = i;
        break;
      }
    }
    setState(() {
      _applyAutoPrice(row);
      _lines.add(row);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _lines.contains(row)) row.quantityFocus.requestFocus();
    });
    await _refreshLastCost(row);
  }

  void _removeLine(_PurchaseLine row) {
    setState(() => _lines.remove(row));
    row.dispose();
  }

  /// Fills [row.price] from the last purchase cost (cost_mm per smallest
  /// unit) converted to the row's billed unit, falling back to the
  /// product's bought price when there is no purchase history. Never
  /// overwrites a price the user typed.
  void _applyAutoPrice(_PurchaseLine row) {
    if (row.priceEdited) return;
    final product = row.product;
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

  /// Fetches the last purchase cost and re-fills the row, unless the row was
  /// removed while the request was in flight.
  Future<void> _refreshLastCost(_PurchaseLine row) async {
    int? costMm;
    try {
      costMm = await widget.repository.lastUnitCostPerSmallestUnitMm(
        row.product.id,
      );
    } catch (_) {
      costMm = null;
    }
    if (!mounted || !_lines.contains(row)) return;
    setState(() {
      row.costMmPerSmallestUnit = costMm;
      _applyAutoPrice(row);
    });
  }

  int? _rowTotal(_PurchaseLine row) {
    final qty = MoneyUtils.stringToMilliunits(row.quantity.text.trim());
    final price = MoneyUtils.stringToMinorUnits(row.price.text.trim());
    if (qty == null || qty <= 0 || price == null || price < 0) return null;
    return MoneyUtils.tryLineTotalMinorUnits(price, qty);
  }

  Widget _unitSelect(_PurchaseLine row) {
    final product = row.product;
    return KitSelect<int>(
      value: row.billedUnitIndex,
      options: [
        for (var i = 0; i < product.unitOptionCount; i++)
          KitOption(
            i,
            product.unitLabelAt(i),
            sub: i == 0
                ? null
                : '1 ${product.parentUnitLabelAt(i)} = '
                      '${MoneyUtils.milliunitsToString(product.packUnits[i - 1].factorMilliunits)} '
                      '${product.unitLabelAt(i)}',
          ),
      ],
      onChanged: product.unitOptionCount <= 1 || _busy
          ? null
          : (i) => setState(() {
              row.billedUnitIndex = i;
              _applyAutoPrice(row);
            }),
    );
  }

  Widget _qtyField(_PurchaseLine row) => KitTextField(
    controller: row.quantity,
    focusNode: row.quantityFocus,
    numeric: true,
    alignRight: true,
    hint: '0',
    onChanged: (_) => setState(() {}),
    onSubmitted: (_) => _searchFocus.requestFocus(),
  );

  Widget _priceField(_PurchaseLine row) => KitTextField(
    controller: row.price,
    numeric: true,
    alignRight: true,
    onChanged: (_) => setState(() => row.priceEdited = true),
    onSubmitted: (_) => _searchFocus.requestFocus(),
  );

  Widget _nameCell(_PurchaseLine row, {String prefix = ''}) {
    final sub = _stockText(row.product) ?? row.product.code;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '$prefix${row.product.name}',
          softWrap: true,
          style: TextStyle(
            color: AppDesign.textStrong,
            fontSize: 13.5,
            fontWeight: FontWeight.w700,
            fontFamily: AppDesign.fontBody,
          ),
        ),
        if (sub.isNotEmpty)
          Text(
            sub,
            softWrap: true,
            style: TextStyle(
              color: AppDesign.textMuted,
              fontSize: 11.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
      ],
    );
  }

  Widget _totalText(_PurchaseLine row) {
    final total = _rowTotal(row);
    return Text(
      total == null ? '—' : formatMoney(total),
      textAlign: TextAlign.right,
      style: AppDesign.data(
        fontSize: 13.5,
        weight: FontWeight.w700,
        color: AppDesign.textStrong,
      ),
    );
  }

  Widget _removeButton(_PurchaseLine row) => RemoveRowButton(
    tooltip: 'Remove ${row.product.name}',
    onTap: _busy ? null : () => _removeLine(row),
  );

  Widget _itemsCard() {
    final search = ItemSearchRow<Product>(
      key: const Key('purchase_search'),
      focusNode: _searchFocus,
      search: _searchItems,
      onPicked: _addProduct,
    );
    if (isPhone(context)) {
      return PhoneLines(
        lines: [
          for (var i = 0; i < _lines.length; i++) _compactLine(i, _lines[i]),
        ],
        search: search,
      );
    }
    return KitCard(
      padding: EdgeInsets.zero,
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 640) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < _lines.length; i++)
                  _phoneLine(i, _lines[i]),
                Padding(padding: const EdgeInsets.all(12), child: search),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                color: AppDesign.headerTint,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                child: _tableRow(
                  const KitHeadCell('No.'),
                  const KitHeadCell('Item'),
                  const KitHeadCell('Unit'),
                  const KitHeadCell('Qty', align: TextAlign.right),
                  const KitHeadCell('Unit price', align: TextAlign.right),
                  const KitHeadCell('Total', align: TextAlign.right),
                  const SizedBox(width: 30),
                ),
              ),
              for (var i = 0; i < _lines.length; i++) _tableLine(i, _lines[i]),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                child: Row(
                  children: [
                    SizedBox(
                      width: 34,
                      child: Text(
                        '${_lines.length + 1}',
                        style: TextStyle(
                          color: AppDesign.textMuted,
                          fontSize: 13,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    ),
                    Expanded(child: search),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// The POS column widths, shared by the header and every line.
  Widget _tableRow(
    Widget no,
    Widget item,
    Widget unit,
    Widget qty,
    Widget price,
    Widget total,
    Widget action,
  ) => Row(
    children: [
      SizedBox(width: 34, child: no),
      Expanded(flex: 5, child: item),
      const SizedBox(width: 8),
      SizedBox(width: 118, child: unit),
      const SizedBox(width: 8),
      SizedBox(width: 90, child: qty),
      const SizedBox(width: 8),
      SizedBox(width: 120, child: price),
      const SizedBox(width: 8),
      Expanded(flex: 3, child: total),
      const SizedBox(width: 10),
      action,
    ],
  );

  Widget _tableLine(int index, _PurchaseLine row) => Container(
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: AppDesign.hairline)),
    ),
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    child: _tableRow(
      Text(
        '${index + 1}',
        style: TextStyle(
          color: AppDesign.textStrong,
          fontSize: 13,
          fontFamily: AppDesign.fontBody,
        ),
      ),
      _nameCell(row),
      _unitSelect(row),
      _qtyField(row),
      _priceField(row),
      _totalText(row),
      _removeButton(row),
    ),
  );

  Widget _compactLine(int index, _PurchaseLine row) {
    final total = _rowTotal(row);
    return PhoneLine(
      key: ObjectKey(row),
      number: index + 1,
      name: row.product.name,
      stock: _stockText(row.product) ?? row.product.code,
      warning: row.quantity.text.trim().isEmpty ? 'Enter a quantity' : null,
      unit: _unitSelect(row),
      qty: _qtyField(row),
      price: _priceField(row),
      total: total == null ? '–' : formatMoney(total),
      trailing: _removeButton(row),
    );
  }

  Widget _phoneLine(int index, _PurchaseLine row) => Container(
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: AppDesign.hairline)),
    ),
    padding: const EdgeInsets.all(12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: _nameCell(row, prefix: '${index + 1}. ')),
            _totalText(row),
            const SizedBox(width: 8),
            _removeButton(row),
          ],
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            QtyStepper(
              controller: row.quantity,
              hint: '0',
              onChanged: (_) => setState(() {}),
            ),
            SizedBox(width: 110, child: _unitSelect(row)),
            SizedBox(width: 120, child: _priceField(row)),
          ],
        ),
      ],
    ),
  );
}
