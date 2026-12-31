import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../core/history/history.dart';
import '../../core/shell/refreshable_tab.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/templates/purchase_print.dart';
import 'package:pdf/widgets.dart' as pw;

import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../../core/utils/plural.dart';
import '../purchasing/new_purchase_screen.dart';
import 'purchase_void_flow.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// Purchased: direct purchases on the shared
/// history engine. The owner's old purchase card lives on as the history
/// card with the pale blue-grey header tint; tap opens the preview with the
/// items table, details and ⋮ Print / Save as PDF.
///
/// Owner decision 2026-12-13: the shop buys through direct purchases only,
/// so this screen lists direct purchases (no supplier orders or receipts).
class PurchasedScreen extends StatefulWidget {
  final DirectPurchaseRepository? directPurchaseRepository;
  final ProductRepository? productRepository;
  final InventoryRepository? inventoryRepository;
  final VoidCallback? onDataChanged;

  /// Shown as a nav tab (no back button) when true.
  final bool embedded;
  final User currentUser;

  const PurchasedScreen({
    super.key,
    this.directPurchaseRepository,
    this.productRepository,
    this.inventoryRepository,
    this.onDataChanged,
    this.embedded = false,
    required this.currentUser,
  });

  @override
  State<PurchasedScreen> createState() => PurchasedScreenState();
}

class PurchasedScreenState extends State<PurchasedScreen>
    with RefreshableTab<PurchasedScreen> {
  @override
  void refreshTab() {
    refresh(silent: true);
  }

  late final PurchaseHistorySource _source = PurchaseHistorySource(
    repository: widget.directPurchaseRepository,
    inventoryRepository: widget.inventoryRepository,
    currentUser: widget.currentUser,
    onEditPurchase: _openEditorPurchase,
    onChanged: _reload.fire,
  );
  final _Reload _reload = _Reload();

  /// Called by the shell after a sync pull or a posting elsewhere.
  Future<void> refresh({bool silent = false}) async => _reload.fire();

  @override
  void dispose() {
    _reload.dispose();
    super.dispose();
  }

  /// The tick opens the list; buying needs Inventory on every device.
  bool get _canPurchase =>
      widget.currentUser.mayDo('purchase_add') &&
      widget.directPurchaseRepository != null &&
      widget.inventoryRepository != null &&
      widget.productRepository != null;

  Future<void> _openNewPurchase() async {
    final posted = await _pushPurchaseForm();
    if (posted == true) {
      widget.onDataChanged?.call();
      _reload.fire();
    }
  }

  Future<bool?> _pushPurchaseForm({DirectPurchase? editing}) {
    final direct = widget.directPurchaseRepository;
    final inventory = widget.inventoryRepository;
    final products = widget.productRepository;
    if (direct == null || inventory == null || products == null) {
      return Future.value(false);
    }
    return Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => NewPurchaseScreen(
          productRepository: products,
          inventoryRepository: inventory,
          repository: direct,
          userId: widget.currentUser.id,
          editing: editing,
        ),
      ),
    );
  }

  /// The purchase preview's "Edit purchase" entry — opens the
  /// purchase form in edit mode for [purchase].
  Future<bool?> _openEditorPurchase(
    BuildContext context,
    DirectPurchase purchase,
  ) =>
      _pushPurchaseForm(editing: purchase);

  @override
  Widget build(BuildContext context) {
    return HistoryScreen(
      title: 'Purchased',
      source: _source,
      showBack: !widget.embedded,
      initialPeriod: DataPeriodPreset.thisMonth,
      reloadSignal: _reload,
      searchHint: 'Search item, store or reference',
      emptyText: 'No purchases in this period',
      actions: [
        if (_canPurchase)
          TopBarPill(
            key: const Key('purchased_new'),
            icon: CupertinoIcons.add,
            label: 'New purchase',
            onTap: _openNewPurchase,
          ),
      ],
    );
  }
}

class _Reload extends ChangeNotifier {
  void fire() => notifyListeners();
}



/// History source for direct purchases.
class PurchaseHistorySource implements HistorySource {
  final DirectPurchaseRepository? repository;
  final InventoryRepository? inventoryRepository;
  final User currentUser;

  /// Pushes NewPurchaseScreen in edit mode for one purchase.
  final Future<bool?> Function(BuildContext context, DirectPurchase purchase)?
      onEditPurchase;

  /// Fired after a preview could have changed the purchase (an edit), so
  /// the owning screen reloads.
  final VoidCallback? onChanged;

  PurchaseHistorySource({
    required this.repository,
    required this.inventoryRepository,
    required this.currentUser,
    this.onEditPurchase,
    this.onChanged,
  });

  final Map<String, DirectPurchase> _byId = {};
  final Map<String, String> _storeNames = {};

  static const int _pageSize = 200;

  @override
  List<HistoryFilter> get filters => const [];

  String storeName(String id) => _storeNames[id] ?? 'Store';

  @override
  Future<List<HistoryEntry>> load(DateRange range) async {
    final repo = repository;
    if (repo == null) return const [];
    final inventory = inventoryRepository;
    if (inventory != null) {
      try {
        _storeNames
          ..clear()
          ..addEntries((await inventory.getStores()).map(
            (s) => MapEntry(s.id, s.name),
          ));
      } catch (_) {
        // Store names are decoration; the purchase still shows.
      }
    }
    // Kept aside until everything is read: a failed read leaves the old
    // purchases on the page instead of a day of 0.
    final byId = <String, DirectPurchase>{};
    final out = <HistoryEntry>[];
    var offset = 0;
    // Newest first: page through every page (purchased_at is stored in two
    // text formats, so text order is not time order) and
    // filter each purchase by its parsed time.
    while (true) {
      final page = await repo.getPurchases(limit: _pageSize, offset: offset);
      for (final p in page) {
        if (p.purchasedAt.isBefore(range.start)) continue;
        if (!p.purchasedAt.isBefore(range.end)) continue;
        byId[p.id] = p;
        out.add(_entryFor(p));
      }
      if (page.length < _pageSize) break;
      offset += _pageSize;
    }
    _byId
      ..clear()
      ..addAll(byId);
    return out;
  }

  HistoryEntry _entryFor(DirectPurchase p) {
    final store = storeName(p.storeId);
    final party = 'Into $store';

    final by = p.purchasedByName ??
        (p.purchasedBy == currentUser.id ? currentUser.username : null);
    final time = toAddisAbabaTime(p.purchasedAt);
    final ref = purchaseReference(p);
    return HistoryEntry(
      id: p.id,
      partyName: party,
      partyInitial: store.isEmpty ? 'P' : store.characters.first.toUpperCase(),
      partySub: by ?? '',
      docNo: ref,
      time: time,
      lines: [
        for (final l in p.lines)
          HistoryLine(
            label: l.productName,
            qtyText: formatQty(l.quantityMilliunits, l.unit),
            amountMinor: l.lineTotalMinorUnits,
          ),
      ],
      chips: [
        ...purchaseVoidChips(p),
        // A corrected purchase carries the grey "Edited" tag.
        if (p.editCount > 0) const StatusChipData('Edited', tone: StatusTone.grey),
        if ((p.notes ?? '').trim().isNotEmpty)
          const StatusChipData('Note', tone: StatusTone.grey),
      ],
      totalMinor: p.totalMinorUnits,
      totalTone: p.isVoided
          ? HistoryTotalTone.greyStruck
          : HistoryTotalTone.green,
      partyStruck: p.isVoided,
      voidNote: p.isVoided
          ? 'Voided by ${p.voidDecidedByName ?? 'the owner'}: ${p.voidReason}'
          : null,
      searchText: [
        party,
        ref,
        p.notes ?? '',
        for (final l in p.lines) l.productName,
      ].join(' ').toLowerCase(),
      filterKeys: const {},
      day: DateTime(time.year, time.month, time.day),
    );
  }

  @override
  HistorySummary summarize(List<HistoryEntry> visible) {
    var total = 0;
    var count = 0;
    for (final e in visible) {
      final purchase = _byId[e.id];
      if (purchase == null || purchase.isVoided) continue;
      count++;
      total += purchase.totalMinorUnits;
    }
    return HistorySummary([
      HistorySummaryItem(plural(count, 'purchase'), ''),
      HistorySummaryItem('Total', formatMoney(total), tone: HistorySummaryTone.green),
    ]);
  }

  @override
  Future<void> open(BuildContext context, HistoryEntry entry) async {
    var purchase = _byId[entry.id];
    if (purchase == null) return;
    if (purchase.lines.isEmpty && repository != null) {
      purchase = await repository!.getPurchase(purchase.id) ?? purchase;
    }
    if (!context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PurchasePreviewScreen(
          purchase: purchase!,
          storeName: storeName(purchase.storeId),
          byName: purchase.purchasedByName ??
              (purchase.purchasedBy == currentUser.id
                  ? currentUser.username
                  : null),
          currentUser: currentUser,
          repository: repository,
          onEditPurchase: onEditPurchase,
        ),
      ),
    );
    // An edit may have landed while the preview was open —
    // re-read the purchase so the card (and its "Edited" tag) is current.
    final fresh = repository == null
        ? null
        : await repository!.getPurchase(entry.id);
    if (fresh != null) _byId[entry.id] = fresh;
    onChanged?.call();
  }
}

/// Purchase preview: details card, Items tab, print and
/// ⋮ Edit purchase / Print / Save as PDF. adds the "Changes"
/// tab listing the purchase's edit revisions.
class PurchasePreviewScreen extends StatefulWidget {
  final DirectPurchase purchase;
  final String storeName;
  final String? byName;

  /// When given, the ⋮ menu carries "Edit purchase" and the
  /// "Changes" tab lists the purchase's revisions.
  final DirectPurchaseRepository? repository;

  /// Pushes the purchase editor (NewPurchaseScreen in edit
  /// mode) with the product/inventory repositories it needs; returns
  /// whether it saved.
  final Future<bool?> Function(BuildContext context, DirectPurchase purchase)?
      onEditPurchase;

  /// Who may void (owner) or ask to void ('inventory').
  final User? currentUser;

  const PurchasePreviewScreen({
    super.key,
    required this.purchase,
    required this.storeName,
    this.byName,
    this.repository,
    this.onEditPurchase,
    this.currentUser,
  });

  @override
  State<PurchasePreviewScreen> createState() => _PurchasePreviewScreenState();
}

class _PurchasePreviewScreenState extends State<PurchasePreviewScreen> {
  DirectPurchase get purchase => widget.purchase;
  String get _reference => purchaseReference(purchase);

  Future<pw.Document> _buildDoc() async => buildPurchasePrint(
    model: PurchasePrintModel(
      number: _reference,
      date: purchase.purchasedAt,
      storeName: widget.storeName,
      lines: [
        for (final l in purchase.lines)
          PurchasePrintLine(
            item: l.productName,
            qty: formatQty(l.quantityMilliunits, l.unit),
            unitCost: MoneyUtils.formatBr(l.unitCostMinorUnits),
            total: MoneyUtils.formatBr(l.lineTotalMinorUnits),
          ),
      ],
      total: MoneyUtils.formatBr(purchase.totalMinorUnits),
    ),
    header: await loadPrintHeader(),
  );

  String get _fileName =>
      printFileName('Purchase', _reference, date: purchase.purchasedAt);

  Future<void> _openEditor(BuildContext context) async {
    final edit = widget.onEditPurchase;
    if (edit == null) return;
    final edited = await edit(context, purchase);
    if (edited == true && context.mounted) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _void() async {
    if (await showVoidPurchaseDialog(
          context,
          repository: widget.repository!,
          purchase: purchase,
          user: widget.currentUser!,
        ) &&
        mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final user = widget.currentUser;
    final open = !purchase.isVoided && !purchase.isVoidPending;
    return HistoryPreviewScaffold(
      title: _reference,
      below: open &&
              widget.repository != null &&
              user != null &&
              (user.mayDo('purchase_void') || user.mayAsk('purchase_void'))
          ? BusyButton(
              key: const Key('purchase_void'),
              label: user.mayDo('purchase_void') ? 'Void purchase' : 'Ask to void',
              style: BusyButtonStyle.outline,
              onPressed: _void,
            )
          : null,
      chips: [
        ...purchaseVoidChips(purchase),
        if (purchase.editCount > 0)
          const StatusChipData('Edited', tone: StatusTone.grey),
      ],
      onPrint: () => printDocument(context, _buildDoc, _fileName),
      moreItems: [
        if (open &&
            widget.repository != null &&
            widget.onEditPurchase != null &&
            (user == null ||
                user.mayDo('purchase_edit') ||
                user.mayDo('purchase_lower') ||
                user.mayAsk('purchase_lower')))
          MoreMenuItem(
            label: user != null &&
                    !user.mayDo('purchase_edit') &&
                    !user.mayDo('purchase_lower')
                ? 'Ask to make it smaller'
                : 'Edit purchase',
            onTap: () => _openEditor(context),
          ),
        MoreMenuItem(
          label: 'Print',
          onTap: () => printDocument(context, _buildDoc, _fileName),
        ),
        MoreMenuItem(
          label: 'Save as PDF',
          onTap: () => savePdfDocument(context, _buildDoc, _fileName),
        ),
      ],
      details: [
        HistoryDetail('Store', widget.storeName),
        HistoryDetail('Date', formatAddisDateTime(purchase.purchasedAt)),
        if (widget.byName != null) HistoryDetail('By', widget.byName!),
        if ((purchase.notes ?? '').trim().isNotEmpty)
          HistoryDetail('Notes', purchase.notes!.trim()),
        if (purchase.editCount > 0)
          HistoryDetail('Edits', '${purchase.editCount}'),
        if (purchase.isVoided)
          HistoryDetail(
            'Voided by ${purchase.voidDecidedByName ?? 'the owner'}',
            purchase.voidReason ?? '',
            tone: AppDesign.danger,
          )
        else if (purchase.voidStatus != null)
          HistoryDetail(
            purchase.isVoidPending ? 'Asked to void' : 'Void rejected',
            purchase.voidReason ?? '',
          ),
        HistoryDetail(
          'Total',
          MoneyUtils.formatBr(purchase.totalMinorUnits),
          tone: const Color(0xFF16A34A),
        ),
      ],
      tabs: [
        HistoryTab(
          'Items',
          (_) => HistoryItemsTable(
            rows: [
              for (final l in purchase.lines)
                HistoryItemRow(
                  name: l.productName,
                  sku: l.unit,
                  qtyText: formatQty(l.quantityMilliunits, l.unit),
                  unitPriceMinor: l.unitCostMinorUnits,
                  totalMinor: l.lineTotalMinorUnits,
                ),
            ],
            totalMinor: purchase.totalMinorUnits,
          ),
        ),
        if (purchase.editCount > 0 && widget.repository != null)
          HistoryTab('Changes', (_) => _ChangesTab(repository: widget.repository!, purchaseId: purchase.id)),
      ],
    );
  }
}

/// "Changes" tab: the purchase's edit revisions, oldest first —
/// date, who, and old -> new per line.
class _ChangesTab extends StatefulWidget {
  final DirectPurchaseRepository repository;
  final String purchaseId;

  const _ChangesTab({required this.repository, required this.purchaseId});

  @override
  State<_ChangesTab> createState() => _ChangesTabState();
}

class _ChangesTabState extends State<_ChangesTab> {
  late Future<List<PurchaseRevision>> _future;

  @override
  void initState() {
    super.initState();
    _future = widget.repository.getPurchaseRevisions(widget.purchaseId);
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<PurchaseRevision>>(
      future: _future,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Center(child: CupertinoActivityIndicator());
        }
        if (snap.hasError) {
          return Center(
            child: Text(
              'Could not load the changes.',
              style: TextStyle(color: AppDesign.textLo, fontSize: 13),
            ),
          );
        }
        final revisions = snap.data ?? const <PurchaseRevision>[];
        if (revisions.isEmpty) {
          return Center(
            child: Text(
              'No changes recorded',
              style: TextStyle(color: AppDesign.textLo, fontSize: 13),
            ),
          );
        }
        // The page around the tabs scrolls; a list in here has no height.
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final rev in revisions) ...[
              KitCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Edit ${rev.revisionNo}',
                            style: TextStyle(
                              color: AppDesign.textHi,
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        Text(
                          formatAddisDateTime(rev.createdAt),
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    for (final row in _revisionRows(rev))
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Text(
                          row,
                          style: TextStyle(
                            color: AppDesign.textHi,
                            fontSize: 13,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
            ],
          ],
        );
      },
    );
  }

  /// "Sugar: 2 Karton -> 5 Karton · 100.00 Br -> 120.00 Br" per product
  /// touched by the revision, plus removed/added markers.
  List<String> _revisionRows(PurchaseRevision rev) {
    final oldLines = rev.oldLines();
    final newLines = rev.newLines();
    String label(Map<String, dynamic> l) =>
        (l['product_name'] as String?) ?? 'Item';
    String qty(Map<String, dynamic> l) => formatQty(
          (l['quantity_milliunits'] as num?)?.toInt() ?? 0,
          (l['unit'] as String?) ?? '',
        );
    String cost(Map<String, dynamic> l) => MoneyUtils.formatBr(
          (l['unit_cost_minor_units'] as num?)?.toInt() ?? 0,
        );
    final byProduct = <String, List<Map<String, dynamic>>>{};
    for (final l in [...oldLines, ...newLines]) {
      byProduct.putIfAbsent(label(l), () => []).add(l);
    }
    return [
      for (final entry in byProduct.entries)
        if (entry.value.length >= 2 ||
            entry.value.where((l) => oldLines.contains(l)).isEmpty)
          '${entry.key}: '
          '${entry.value.any((l) => oldLines.contains(l)) ? '${qty(entry.value.firstWhere((l) => oldLines.contains(l)))} · ${cost(entry.value.firstWhere((l) => oldLines.contains(l)))}' : '—'}'
          ' → '
          '${entry.value.any((l) => newLines.contains(l)) ? '${qty(entry.value.firstWhere((l) => newLines.contains(l)))} · ${cost(entry.value.firstWhere((l) => newLines.contains(l)))}' : '—'}',
    ];
  }
}
