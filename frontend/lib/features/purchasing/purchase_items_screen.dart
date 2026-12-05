import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';

import '../../core/theme/app_design.dart';

/// Direct Purchase — Phase 1: the Purchase Items step.
///
/// A draft-only line-entry screen: the cashier picks real catalogue products,
/// enters quantities and unit prices, and sees a live row total. Nothing is
/// persisted — the eventual Select Store and Payment & Review steps and the
/// purchase transaction are later phases. The product list arrives already
/// loaded through the parent composition layer ([PurchasingData.products]);
/// this widget never queries a repository itself.
class PurchaseItemsScreen extends StatefulWidget {
  /// Active catalogue products supplied by the parent screen.
  final List<Product> products;

  /// Shared draft rows. When supplied by the three-step flow, the owning
  /// [DirectPurchaseFlow] keeps them alive across Select Store and Payment &
  /// Review and disposes them itself — this screen must not dispose a list
  /// it does not own.
  final List<PurchaseItemRow>? rows;

  /// When non-null a "Next" button renders under Add Item, advancing the
  /// draft to the Select Store step.
  final VoidCallback? onNext;

  const PurchaseItemsScreen({
    super.key,
    required this.products,
    this.rows,
    this.onNext,
  });

  @override
  State<PurchaseItemsScreen> createState() => PurchaseItemsScreenState();
}

/// One editable purchase line. Owns its product selection, quantity and
/// purchase-price input, plus the product's inventory unit (retained for the
/// later steps — deliberately never rendered as an input).
class PurchaseItemRow {
  Product? product;
  final TextEditingController quantity = TextEditingController();
  final TextEditingController price = TextEditingController();
  final FocusNode quantityFocus = FocusNode();
  final FocusNode priceFocus = FocusNode();

  PurchaseItemRow();

  String? get productId => product?.id;
  String get unit => product?.unit ?? '';

  void dispose() {
    quantity.dispose();
    price.dispose();
    quantityFocus.dispose();
    priceFocus.dispose();
  }
}

class PurchaseItemsScreenState extends State<PurchaseItemsScreen> {
  /// Outfit is scoped to this screen only — the global theme stays Geist.
  static const String _font = 'Outfit';

  // Owner-supplied measurements (393 x 852 reference).
  static const double _headerHeight = 53;
  static const double _headerRadius = 16;
  static const double _pagePadding = 16;
  static const double _gapBelowHeader = 24;
  static const double _labelSize = 13;
  static const double _gapBelowLabels = 12;
  static const double _itemWidth = 168;
  static const double _qtyWidth = 64;
  static const double _priceWidth = 86;
  static const double _fieldHeight = 32;
  static const double _itemQtyGap = 5;
  static const double _qtyPriceGap = 8;
  static const double _totalGap = 22;
  static const double _totalWidth = 96;
  static const double _rowSpacing = 11;
  static const double _addButtonWidth = 316;
  static const double _addButtonHeight = 36;
  static const double _addButtonGap = 12;
  static const double _inputRadius = 10;
  static const double _buttonRadius = 18;

  /// Exactly one blank row on open — no prefilled products. When the flow
  /// supplies [PurchaseItemsScreen.rows] this is that shared list instead.
  late final List<PurchaseItemRow> _rows =
      widget.rows ?? <PurchaseItemRow>[PurchaseItemRow()];

  /// Read-only view of the draft rows (tests and later wizard steps).
  List<PurchaseItemRow> get rows => List.unmodifiable(_rows);

  @override
  void dispose() {
    // Rows owned by the flow's draft outlive this screen — only dispose a
    // list this widget created itself.
    if (widget.rows == null) {
      for (final row in _rows) {
        row.dispose();
      }
    }
    super.dispose();
  }

  void _addRow() => setState(() => _rows.add(PurchaseItemRow()));

  Future<void> _pickProduct(PurchaseItemRow row) async {
    final product = await showCupertinoModalPopup<Product>(
      context: context,
      builder: (_) => _ProductPickerSheet(products: widget.products),
    );
    if (product == null || !mounted) return;
    setState(() => row.product = product);
  }

  /// Live row total in minor units, or null while the row is incomplete.
  /// Exact integer math only — see [MoneyUtils.tryLineTotalMinorUnits].
  int? _rowTotal(PurchaseItemRow row) {
    final product = row.product;
    if (product == null) return null;
    final qty = MoneyUtils.stringToMilliunits(row.quantity.text.trim());
    final price = MoneyUtils.stringToMinorUnits(row.price.text.trim());
    if (qty == null || qty <= 0 || price == null || price < 0) return null;
    return MoneyUtils.tryLineTotalMinorUnits(price, qty);
  }

  TextStyle _text({
    Color? color,
    double? size,
    FontWeight? weight,
    double? height,
  }) =>
      TextStyle(
        fontFamily: _font,
        color: color ?? AppDesign.textHi,
        fontSize: size ?? 14,
        fontWeight: weight ?? FontWeight.w400,
        height: height,
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _header(),
            const SizedBox(height: _gapBelowHeader),
            Expanded(child: _body()),
          ],
        ),
      ),
    );
  }

  Widget _header() {
    return Container(
      height: _headerHeight,
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: const BorderRadius.vertical(
          bottom: Radius.circular(_headerRadius),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: _pagePadding),
      child: Row(
        children: [
          Pressable(
            onTap: () => Navigator.of(context).maybePop(),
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
              'Purchase Items',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: _text(size: 17, weight: FontWeight.w700, height: 1.2),
            ),
          ),
        ],
      ),
    );
  }

  Widget _body() {
    return SingleChildScrollView(
      padding: const EdgeInsets.only(bottom: 24),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: _pagePadding),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _columnLabels(),
              const SizedBox(height: _gapBelowLabels),
              for (var i = 0; i < _rows.length; i++) ...[
                _itemRow(_rows[i]),
                SizedBox(height: i == _rows.length - 1 ? _addButtonGap : _rowSpacing),
              ],
              _addItemButton(),
              if (widget.onNext != null) ...[
                const SizedBox(height: _addButtonGap),
                _nextButton(),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// Column captions aligned over the fixed-width fields. The trailing total
  /// column scrolls horizontally with the rows.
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
          style: _text(
            color: AppDesign.textLo,
            size: _labelSize,
            weight: FontWeight.w600,
          ),
        ),
      );
    }

    return SizedBox(
      height: _fieldHeight,
      child: Row(
        children: [
          label('Item'),
          const SizedBox(width: _itemQtyGap),
          SizedBox(
            width: _qtyWidth,
            child: label('Quantity', center: true),
          ),
          const SizedBox(width: _qtyPriceGap),
          SizedBox(
            width: _priceWidth,
            child: label('Unit Price', right: true),
          ),
          const SizedBox(width: _totalGap),
          SizedBox(
            width: _totalWidth,
            child: label('Total', right: true),
          ),
        ],
      ),
    );
  }

  Widget _itemRow(PurchaseItemRow row) {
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
                    style: _text(
                      color: AppDesign.textHi,
                      size: 13,
                      weight: FontWeight.w600,
                      height: 1.2,
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  /// Shared chrome for the three 32px inputs: soft-card fill, 10px radius,
  /// no border and no shadow. Text fields inside use a collapsed decoration
  /// so focus never adds a border or extra height.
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

  Widget _itemField(PurchaseItemRow row) {
    final product = row.product;
    return Pressable(
      onTap: () => _pickProduct(row),
      child: _fieldShell(
        width: _itemWidth,
        child: Row(
          children: [
            Expanded(
              child: Text(
                product?.name ?? 'Select Item',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _text(
                  color: product == null
                      ? AppDesign.textFaint
                      : AppDesign.textHi,
                  size: 13,
                  height: 1.2,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Icon(
              CupertinoIcons.chevron_down,
              size: 12,
              color: AppDesign.textFaint,
            ),
          ],
        ),
      ),
    );
  }

  Widget _quantityField(PurchaseItemRow row) {
    return _fieldShell(
      width: _qtyWidth,
      child: TextField(
        controller: row.quantity,
        focusNode: row.quantityFocus,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        textAlign: TextAlign.center,
        textAlignVertical: TextAlignVertical.center,
        style: _text(size: 13, height: 1.2),
        decoration: InputDecoration.collapsed(
          hintText: '0.0',
          hintStyle: _text(color: AppDesign.textFaint, size: 13, height: 1.2),
        ),
        onChanged: (_) => setState(() {}),
      ),
    );
  }

  Widget _priceField(PurchaseItemRow row) {
    return _fieldShell(
      width: _priceWidth,
      child: TextField(
        controller: row.price,
        focusNode: row.priceFocus,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        textAlign: TextAlign.right,
        textAlignVertical: TextAlignVertical.center,
        style: _text(size: 13, height: 1.2),
        decoration: InputDecoration.collapsed(
          hintText: 'Price',
          hintStyle: _text(color: AppDesign.textFaint, size: 13, height: 1.2),
        ),
        onChanged: (_) => setState(() {}),
      ),
    );
  }

  Widget _addItemButton() {
    return Pressable(
      onTap: _addRow,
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
              style: _text(
                color: AppDesign.accent,
                size: 13,
                weight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Solid-accent advance button shown only inside the three-step flow.
  Widget _nextButton() {
    return Pressable(
      onTap: widget.onNext,
      child: Container(
        width: _addButtonWidth,
        height: 44,
        decoration: BoxDecoration(
          color: AppDesign.accent,
          borderRadius: BorderRadius.circular(_buttonRadius),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              'Next',
              style: _text(
                color: AppDesign.onBlue,
                size: 14,
                weight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 8),
            Icon(
              CupertinoIcons.chevron_right,
              size: 14,
              color: AppDesign.onBlue,
            ),
          ],
        ),
      ),
    );
  }
}

/// Searchable catalogue picker shown as a bottom sheet. Filters the already
/// loaded active product list client-side by name or code — no repository
/// calls happen here.
class _ProductPickerSheet extends StatefulWidget {
  final List<Product> products;

  const _ProductPickerSheet({required this.products});

  @override
  State<_ProductPickerSheet> createState() => _ProductPickerSheetState();
}

class _ProductPickerSheetState extends State<_ProductPickerSheet> {
  static const String _font = 'Outfit';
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

  TextStyle _text({
    Color? color,
    double? size,
    FontWeight? weight,
  }) =>
      TextStyle(
        fontFamily: _font,
        color: color ?? AppDesign.textHi,
        fontSize: size ?? 14,
        fontWeight: weight ?? FontWeight.w400,
      );

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final height = (media.size.height * 0.6).clamp(280.0, 480.0);
    final results = _filtered;
    return Align(
      alignment: Alignment.bottomCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 560),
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
                        style: _text(size: 13),
                        decoration: InputDecoration.collapsed(
                          hintText: 'Search products',
                          hintStyle: _text(
                            color: AppDesign.textFaint,
                            size: 13,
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
                                style: _text(
                                  color: AppDesign.textLo,
                                  size: 13,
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
                                              style: _text(
                                                size: 14,
                                                weight: FontWeight.w600,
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
                                              style: _text(
                                                color: AppDesign.textLo,
                                                size: 12,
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
