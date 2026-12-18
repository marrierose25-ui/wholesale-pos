import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../core/history/history.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/templates/purchase_print.dart';
import 'package:pdf/widgets.dart' as pw;

import '../../core/theme/data_kit/data_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../purchasing/new_purchase_screen.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// Purchased (Round 3, D11, mockup 23): direct purchases on the shared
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

class PurchasedScreenState extends State<PurchasedScreen> {
  late final PurchaseHistorySource _source = PurchaseHistorySource(
    repository: widget.directPurchaseRepository,
    inventoryRepository: widget.inventoryRepository,
    currentUser: widget.currentUser,
  );
  final _Reload _reload = _Reload();

  /// Called by the shell after a sync pull or a posting elsewhere.
  Future<void> refresh({bool silent = false}) async => _reload.fire();

  @override
  void dispose() {
    _reload.dispose();
    super.dispose();
  }

  bool get _canPurchase =>
      widget.directPurchaseRepository != null &&
      widget.inventoryRepository != null &&
      widget.productRepository != null;

  Future<void> _openNewPurchase() async {
    final direct = widget.directPurchaseRepository;
    final inventory = widget.inventoryRepository;
    final products = widget.productRepository;
    if (direct == null || inventory == null || products == null) return;
    final posted = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => NewPurchaseScreen(
          productRepository: products,
          inventoryRepository: inventory,
          repository: direct,
          userId: widget.currentUser.id,
        ),
      ),
    );
    if (posted == true) {
      widget.onDataChanged?.call();
      _reload.fire();
    }
  }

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

/// "Cash" / "Bank" / "Credit" for a purchase payment method.
String purchasePaymentLabel(String method) => switch (method.toUpperCase()) {
  'BANK' => 'Bank',
  'LOAN' => 'Credit',
  _ => 'Cash',
};

/// Short reference shown on cards, previews and prints.
String purchaseReference(DirectPurchase p) =>
    'DP-${p.id.substring(0, p.id.length < 8 ? p.id.length : 8).toUpperCase()}';

/// The old purchase card header colour family (light #EEF2F7).
const Color kPurchaseHeaderTint = Color(0xFFEEF2F7);

/// History source for direct purchases.
class PurchaseHistorySource implements HistorySource {
  final DirectPurchaseRepository? repository;
  final InventoryRepository? inventoryRepository;
  final User currentUser;

  PurchaseHistorySource({
    required this.repository,
    required this.inventoryRepository,
    required this.currentUser,
  });

  final Map<String, DirectPurchase> _byId = {};
  final Map<String, String> _storeNames = {};

  static const int _pageSize = 200;

  @override
  List<HistoryFilter> get filters => const [
    HistoryFilter('cash', 'Cash'),
    HistoryFilter('bank', 'Bank'),
    HistoryFilter('credit', 'Credit'),
  ];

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
    _byId.clear();
    final out = <HistoryEntry>[];
    var offset = 0;
    // Newest first: page until a purchase falls before the range start.
    while (true) {
      final page = await repo.getPurchases(limit: _pageSize, offset: offset);
      var reachedStart = false;
      for (final p in page) {
        if (p.purchasedAt.isBefore(range.start)) {
          reachedStart = true;
          break;
        }
        if (!p.purchasedAt.isBefore(range.end)) continue;
        _byId[p.id] = p;
        out.add(_entryFor(p));
      }
      if (reachedStart || page.length < _pageSize) break;
      offset += _pageSize;
    }
    return out;
  }

  HistoryEntry _entryFor(DirectPurchase p) {
    final store = storeName(p.storeId);
    final party = 'Into $store';
    final pay = purchasePaymentLabel(p.paymentMethod);
    final by = p.purchasedBy == currentUser.id ? currentUser.username : null;
    final time = toAddisAbabaTime(p.purchasedAt);
    final ref = purchaseReference(p);
    final cancelled = p.status.toUpperCase() == 'CANCELLED' ||
        p.status.toUpperCase() == 'VOIDED';
    return HistoryEntry(
      id: p.id,
      partyName: party,
      partyInitial: store.isEmpty ? 'P' : store[0].toUpperCase(),
      partySub: [?by, pay].join(' · '),
      docNo: ref,
      time: time,
      headerTint: kPurchaseHeaderTint,
      lines: [
        for (final l in p.lines)
          HistoryLine(
            label: l.productName,
            qtyText: formatQty(l.quantityMilliunits, l.unit),
            amountMinor: l.lineTotalMinorUnits,
          ),
      ],
      chips: [
        StatusChipData(
          pay,
          tone: pay == 'Credit' ? StatusTone.amber : StatusTone.green,
        ),
        if ((p.notes ?? '').trim().isNotEmpty)
          const StatusChipData('Note', tone: StatusTone.grey),
      ],
      totalMinor: p.totalMinorUnits,
      totalTone: cancelled
          ? HistoryTotalTone.greyStruck
          : HistoryTotalTone.green,
      searchText: [
        party,
        ref,
        pay,
        p.notes ?? '',
        for (final l in p.lines) l.productName,
      ].join(' ').toLowerCase(),
      filterKeys: {pay.toLowerCase()},
      day: DateTime(time.year, time.month, time.day),
    );
  }

  @override
  HistorySummary summarize(List<HistoryEntry> visible) {
    var total = 0, cash = 0, bank = 0, credit = 0;
    for (final e in visible) {
      final p = _byId[e.id];
      if (p == null) continue;
      total += p.totalMinorUnits;
      switch (p.paymentMethod.toUpperCase()) {
        case 'BANK':
          bank += p.totalMinorUnits;
        case 'LOAN':
          credit += p.totalMinorUnits;
        default:
          cash += p.totalMinorUnits;
      }
    }
    return HistorySummary([
      HistorySummaryItem('${visible.length} purchases', ''),
      HistorySummaryItem(
        'Total',
        formatMoney(total),
        tone: HistorySummaryTone.green,
      ),
      HistorySummaryItem('Cash', formatMoney(cash)),
      HistorySummaryItem('Bank', formatMoney(bank)),
      if (credit > 0)
        HistorySummaryItem(
          'Credit',
          formatMoney(credit),
          tone: HistorySummaryTone.amber,
        ),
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
          byName: purchase.purchasedBy == currentUser.id
              ? currentUser.username
              : null,
        ),
      ),
    );
  }
}

/// Purchase preview (mockup 02 layout): details card, Items tab, print and
/// ⋮ Print / Save as PDF.
class PurchasePreviewScreen extends StatelessWidget {
  final DirectPurchase purchase;
  final String storeName;
  final String? byName;

  const PurchasePreviewScreen({
    super.key,
    required this.purchase,
    required this.storeName,
    this.byName,
  });

  String get _reference => purchaseReference(purchase);

  Future<pw.Document> _buildDoc() async => buildPurchasePrint(
    model: PurchasePrintModel(
      number: _reference,
      date: purchase.purchasedAt,
      storeName: storeName,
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

  @override
  Widget build(BuildContext context) {
    final pay = purchasePaymentLabel(purchase.paymentMethod);
    return HistoryPreviewScaffold(
      title: _reference,
      chips: [
        StatusChipData(
          pay,
          tone: pay == 'Credit' ? StatusTone.amber : StatusTone.green,
        ),
      ],
      onPrint: () => printDocument(context, _buildDoc, _fileName),
      moreItems: [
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
        HistoryDetail('Store', storeName),
        HistoryDetail('Date', formatAddisDateTime(purchase.purchasedAt)),
        if (byName != null) HistoryDetail('By', byName!),
        HistoryDetail('Payment', pay),
        if ((purchase.notes ?? '').trim().isNotEmpty)
          HistoryDetail('Notes', purchase.notes!.trim()),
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
      ],
    );
  }
}
