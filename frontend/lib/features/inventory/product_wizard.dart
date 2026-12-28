import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../../core/auth/features.dart';
import '../../core/theme/app_design.dart';
import '../../core/utils/proof_photo_codec.dart';

import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';

/// Two-step product creation wizard per the reference UI spec.
///
/// Step 1: Product details
///   - Images (up to 5, reorderable)
///   - Product Name (required)
///   - Unit Type (required, autocomplete from existing units)
///   - Bought Price (required, minor units)
///   - Selling Price (required, minor units)
///
/// Step 2: Stock & categorization
///   - SKU (auto-generated from name, editable)
///   - Reorder Quantity (required, milliunits)
///   - Category (autocomplete from existing categories + "New category")
///   - Multi-store: one "Add Quantity" row per store (qty + reorder)
///
/// Nothing is persisted until Done. The Done write is a single atomic
/// repository call — the product, its images, and opening stock for all
/// selected stores commit or roll back together.
class ProductWizard extends StatefulWidget {
  final InventoryRepository repository;
  final List<Store> stores;

  /// When set, the wizard runs in edit mode: catalog fields pre-populated
  /// from this product, per-store stock rows loaded live, and Done writes
  /// through [ProductRepository.update] plus the stock ledger instead of
  /// creating a new product.
  final Product? existingProduct;

  /// Backs the catalog write in edit mode. Create mode never needs it.
  final ProductRepository? productRepository;
  final ProductImageRepository? productImageRepository;

  /// Movement ledger used by the edit-mode packaging guard: a conversion
  /// change is refused once stock or transaction history exists.
  final StockOperationsRepository? stockOperationsRepository;

  /// The user id recorded on ledger entries written during edit mode.
  final String? actorUserId;

  /// The signed-in user. Without `cost_profit` the bought-price field is
  /// hidden and the product's existing bought price is preserved on save
  /// (a cost field must never be lost by a user who can't see it).
  final User? currentUser;

  /// Called with true when a product was created (the list should reload).
  final ValueChanged<bool> onFinished;

  const ProductWizard({
    super.key,
    required this.repository,
    required this.stores,
    required this.onFinished,
    this.existingProduct,
    this.productRepository,
    this.productImageRepository,
    this.stockOperationsRepository,
    this.actorUserId,
    this.currentUser,
  });

  /// Opens the wizard as a full-screen dialog. Resolves true when a
  /// product was created or edited.
  static Future<bool?> show(
    BuildContext context, {
    required InventoryRepository repository,
    required List<Store> stores,
    Product? existingProduct,
    ProductRepository? productRepository,
    ProductImageRepository? productImageRepository,
    StockOperationsRepository? stockOperationsRepository,
    String? actorUserId,
    User? currentUser,
  }) {
    return Navigator.of(context).push<bool>(
      PageRouteBuilder<bool>(
        opaque: true,
        pageBuilder: (_, _, _) => ProductWizard(
          repository: repository,
          stores: stores,
          existingProduct: existingProduct,
          productRepository: productRepository,
          productImageRepository: productImageRepository,
          stockOperationsRepository: stockOperationsRepository,
          actorUserId: actorUserId,
          currentUser: currentUser,
          onFinished: (created) => Navigator.of(context).pop(created),
        ),
        transitionsBuilder: (_, animation, _, child) =>
            FadeTransition(opacity: animation, child: child),
      ),
    );
  }

  @override
  State<ProductWizard> createState() => _ProductWizardState();
}

class _ProductWizardState extends State<ProductWizard> {
  static const _uuid = Uuid();

  /// The new item's id and time, the same for every press: a save whose
  /// answer got lost must not add the item twice.
  final String _newId = _uuid.v4();
  final DateTime _openedAt = DateTime.now();
  static const _defaultUnits = [
    'Pieces',
    'Boxes',
    'Kilograms',
    'Grams',
    'Litres',
    'Millilitres',
  ];

  int _step = 0;
  bool _saving = false;

  // If the catalogue+opening-stock transaction succeeds but photo replacement
  // fails, retries must finish photo persistence instead of creating a duplicate.
  String? _createdProductId;

  // Step 1 state — spec: free-text fields with autocomplete.
  final _nameController = TextEditingController();
  final List<String?> _images = List.filled(5, null); // up to 5 images
  final List<String?> _imageIds = List.filled(5, null);
  Future<void>? _existingImagesLoad;
  bool _imageLoadFailed = false;
  final _unitController = TextEditingController();

  /// Extra smaller units inside [Product.unit] (e.g. Pack, then Piece).
  /// [Product.unit] is the biggest unit — the one prices are quoted per —
  /// and each row records one smaller unit plus how many of it fit inside
  /// the unit directly above, which the sale line turns into the stock
  /// deduction factor.
  final List<_PackUnitRow> _packRows = [];
  final _boughtController = TextEditingController();
  final _sellingController = TextEditingController();
  final _discountController = TextEditingController();
  final _workersController = TextEditingController();
  final _descriptionController = TextEditingController();
  bool _isActive = true;
  int _nextSkuNumber = 1;
  bool _skuCounterReady = false;

  // Step 2 state
  final _skuController = TextEditingController();
  final _reorderController = TextEditingController();
  final _categoryController = TextEditingController();
  bool _additionalInfoExpanded = false;

  /// Spec "Added Quantities": each row pairs a warehouse dropdown with an
  /// Onhand field; rows are appended by the "Add Quantity of Warehouse"
  /// button and removed by the trash button.
  final List<_StoreQtyRow> _qtyRows = [];
  List<Store> _stores = [];
  List<String> _existingUnits = [];
  List<String> _existingCategories = [];

  /// Edit mode: store ids that already have a stock row for this product.
  /// Ledger writes throw for stores without one, so only those are editable.
  final Set<String> _stockedStoreIds = {};

  /// Edit mode: on-hand value first shown per stocked store; a save with an
  /// unchanged value skips that store so no zero-delta ledger write lands.
  final Map<String, int> _prefilledOnHand = {};

  String? _step1Error;
  String? _step2Error;

  /// Edit mode is on when [widget.existingProduct] is set.
  bool get _editing => widget.existingProduct != null;

  bool get _canSeeCosts => canSeeCosts(widget.currentUser);

  @override
  void initState() {
    super.initState();
    _stores = widget.stores;
    final existing = widget.existingProduct;
    _additionalInfoExpanded = !_editing;
    if (existing != null) {
      _prefillFrom(existing);
      _existingImagesLoad = _loadExistingImages(existing.id);
    }
    _loadExistingUnitsAndCategories();
    _nameController.addListener(_onNameChanged);
  }

  /// Seeds every controller from the product being edited. Image and store
  /// stocks arrive via the async loads below; catalog fields are synchronous.
  void _prefillFrom(Product existing) {
    _nameController.text = existing.name;
    _skuController.text = existing.code;
    _unitController.text = existing.unit;
    _categoryController.text = existing.category ?? '';
    _boughtController.text = MoneyUtils.minorUnitsToString(
      existing.boughtPriceMinorUnits,
    );
    _sellingController.text = MoneyUtils.minorUnitsToString(
      existing.sellingPriceMinorUnits,
    );
    _discountController.text = (existing.discountPriceMinorUnits ?? 0) > 0 ? MoneyUtils.minorUnitsToString(existing.discountPriceMinorUnits!) : '';
    _workersController.text = MoneyUtils.minorUnitsToString(
      existing.workersPriceMinorUnits,
    );
    _descriptionController.text = existing.descriptionText ?? '';
    _isActive = existing.isActive;
    for (final pack in existing.packUnits) {
      final row = _PackUnitRow();
      row.unitController.text = pack.unit;
      row.containsController.text = MoneyUtils.milliunitsToString(
        pack.factorMilliunits,
      );
      if (pack.priceMinorUnits != null) {
        row.priceController.text = MoneyUtils.minorUnitsToString(
          pack.priceMinorUnits!,
        );
      }
      _packRows.add(row);
    }
    if (existing.imageData != null) {
      _images[0] = existing.imageData;
      _imageIds[0] = existing.imageId ?? 'primary';
    }
  }

  @override
  void dispose() {
    for (final c in [
      _nameController,
      _unitController,
      _boughtController,
      _sellingController,
      _discountController,
      _workersController,
      _descriptionController,
      _skuController,
      _reorderController,
      _categoryController,
      for (final r in _qtyRows) r.qtyController,
      for (final r in _packRows) ...[
        r.unitController,
        r.containsController,
        r.priceController,
      ],
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _loadExistingUnitsAndCategories() async {
    try {
      final inventory = await widget.repository.getInventory();
      if (!mounted) return;
      final units = <String>{};
      final categories = <String>{};
      final existing = widget.existingProduct;
      var maxSku = 0;
      final skuPattern = RegExp(r'^SKU-(\d+)$', caseSensitive: false);
      for (final item in inventory) {
        final p = item.product;
        final match = skuPattern.firstMatch(p.code.trim());
        if (match != null) {
          final parsed = int.tryParse(match.group(1) ?? '');
          if (parsed != null && parsed > maxSku) maxSku = parsed;
        }
        if (p.unit.isNotEmpty) units.add(p.unit);
        if (p.category?.isNotEmpty ?? false) categories.add(p.category!);
        if (existing != null && p.id == existing.id) {
          for (final s in item.stocks) {
            _stockedStoreIds.add(s.storeId);
            _prefilledOnHand[s.storeId] = s.onHandMilliunits;
            if (_reorderController.text.isEmpty) {
              // Stored reorder is smallest-unit milliunits; the field is
              // quoted in the biggest unit.
              final factor = existing.unitFactorMilliunitsAt(0);
              _reorderController.text = MoneyUtils.milliunitsToString(
                (s.reorderMilliunits * 1000 + factor ~/ 2) ~/ factor,
              );
            }
          }
        }
      }
      if (!mounted) return;
      setState(() {
        _existingUnits = units.toList()..sort();
        _existingCategories = categories.toList()..sort();
        _nextSkuNumber = maxSku + 1;
        _skuCounterReady = true;
        if (!_editing && _skuController.text.isEmpty) {
          _autoGenerateSku();
        }
        // Edit mode: one read-only quantity row per stocked store.
        final edited = widget.existingProduct;
        if (_editing && edited != null && _qtyRows.isEmpty) {
          for (final store in _stores) {
            if (!_stockedStoreIds.contains(store.id)) continue;
            final row = _StoreQtyRow(storeId: store.id, store: store);
            // Read-only display: show the stock broken down across the
            // unit chain (e.g. "1 Carton + 3 Piece").
            row.qtyController.text = edited.formatStockBreakdown(
              _prefilledOnHand[store.id] ?? 0,
            );
            _qtyRows.add(row);
          }
        }
      });
    } catch (_) {
      // ignore - autocomplete is optional
    }
  }

  /// Stores that may still be picked on a row: every store minus the ones
  /// already claimed by another row.
  List<Store> _availableStoresFor(_StoreQtyRow row) {
    final claimed = <String>{
      for (final r in _qtyRows)
        if (!identical(r, row) && r.storeId != null) r.storeId!,
    };
    return _stores.where((s) => !claimed.contains(s.id)).toList();
  }

  void _onNameChanged() {
    if (_step == 0 && _skuController.text.isEmpty) {
      _autoGenerateSku();
    }
    setState(() {});
  }

  void _autoGenerateSku() {
    if (_editing || !_skuCounterReady || _skuController.text.isNotEmpty) return;
    _skuController.text = 'SKU-${_nextSkuNumber.toString().padLeft(5, '0')}';
  }

  String get _effectiveUnit => _unitController.text.trim();

  /// First sub-unit row problem, or null when every row is either empty or
  /// complete. Rows chain downward: each unit must be unique across the
  /// whole chain and record how many of it fit inside the unit above.
  String? get _packRowsError {
    final seen = <String>{_effectiveUnit.toLowerCase()};
    var parent = _effectiveUnit;
    for (final row in _packRows) {
      final unit = row.unitController.text.trim();
      final contains = row.containsController.text.trim();
      final price = row.priceController.text.trim();
      if (unit.isEmpty && contains.isEmpty && price.isEmpty) continue;
      if (unit.isEmpty) return 'Name every smaller unit or clear the row.';
      if (!seen.add(unit.toLowerCase())) {
        return '"$unit" is already used by another unit.';
      }
      final perParent = MoneyUtils.stringToMilliunits(contains);
      if (perParent == null || perParent <= 0) {
        return '"$unit" needs how many fit inside 1 $parent.';
      }
      if (price.isNotEmpty) {
        final priceMinor = MoneyUtils.stringToMinorUnits(price);
        if (priceMinor == null || priceMinor < 0) {
          return '"$unit" has an invalid price — leave it empty to price '
              'it automatically.';
        }
      }
      parent = unit;
    }
    return null;
  }

  List<ProductPackUnit> get _packUnits => [
    for (final row in _packRows)
      if (row.unitController.text.trim().isNotEmpty)
        ProductPackUnit(
          unit: row.unitController.text.trim(),
          factorMilliunits:
              MoneyUtils.stringToMilliunits(row.containsController.text) ?? 0,
          priceMinorUnits: row.priceController.text.trim().isEmpty
              ? null
              : MoneyUtils.stringToMinorUnits(row.priceController.text),
        ),
  ];

  /// Unit labels a stock-quantity row may be entered in: the biggest unit
  /// first, then each configured smaller unit in chain order.
  List<String> get _entryUnitLabels => [
    _effectiveUnit,
    for (final row in _packRows)
      if (row.unitController.text.trim().isNotEmpty)
        row.unitController.text.trim(),
  ];

  /// Auto-derived sell price for pack row [packIndex] (chain unit index
  /// packIndex + 1), or null when the selling price is not yet valid.
  String? _derivedPriceHint(int packIndex) {
    final packs = _packUnits;
    if (packIndex >= packs.length) return null;
    final sellingMinor = MoneyUtils.stringToMinorUnits(_sellingController.text);
    if (sellingMinor == null) return null;
    final unitIndex = packIndex + 1;
    final perBilled = Product.unitFactorMilliunitsForChain(unitIndex, packs);
    final perBiggest = Product.unitFactorMilliunitsForChain(0, packs);
    if (perBilled <= 0 || perBiggest <= 0) return null;
    final derived = (sellingMinor * perBilled + perBiggest ~/ 2) ~/ perBiggest;
    return 'Auto: ${MoneyUtils.minorUnitsToString(derived)} per '
        '${packs[packIndex].unit}';
  }

  /// Owner decision 2026-12-13 (replaces an older lock): unit sizes may
  /// change on a stocked product. The repository keeps the count in the
  /// biggest unit and rescales the smaller-unit stock through the ledger;
  /// this only asks the owner to confirm what will happen. Returns false when
  /// they cancel. A relabel, or a change that keeps the biggest unit's total
  /// size, moves no stock and asks nothing.
  Future<bool> _confirmPackConversion() async {
    final existing = widget.existingProduct;
    if (existing == null) return true;
    final oldTotal = Product.unitFactorMilliunitsForChain(
      0,
      existing.packUnits,
    );
    final newTotal = Product.unitFactorMilliunitsForChain(0, _packUnits);
    if (oldTotal == newTotal) return true;

    var stocked = <({String store, int onHand})>[];
    var checked = true;
    try {
      final inventory = await widget.repository.getInventory();
      for (final item in inventory) {
        if (item.product.id != existing.id) continue;
        stocked = [
          for (final s in item.stocks)
            if (s.onHandMilliunits != 0)
              (store: s.storeName, onHand: s.onHandMilliunits),
        ];
      }
    } catch (_) {
      // Could not read stock: still confirm, since stock may exist.
      checked = false;
    }
    if (checked && stocked.isEmpty) return true;
    if (!mounted) return false;

    final biggest = existing.unit;
    String count(int m) {
      final v = m / oldTotal;
      return v == v.roundToDouble()
          ? v.round().toString()
          : v.toStringAsFixed(2);
    }

    final lines = [
      for (final s in stocked) '${s.store}: ${count(s.onHand)} $biggest',
    ];
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Change unit sizes?'),
        content: SingleChildScrollView(
          child: Text(
            'This product has stock. The number of $biggest in stock stays '
            'the same and the smaller units are recalculated to match the '
            'new size.'
            '${lines.isEmpty ? '' : '\n\n${lines.join('\n')}'}'
            '\n\nThe change is recorded as a stock adjustment.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Change unit sizes'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  String get _effectiveCategory => _categoryController.text.trim().isEmpty ||
      _categoryController.text.trim().toLowerCase() == 'others'
      ? 'Others' : _categoryController.text.trim();

  bool get _step1Valid {
    if (_nameController.text.trim().isEmpty) return false;
    if (_effectiveUnit.isEmpty) return false;
    if (_canSeeCosts &&
        MoneyUtils.stringToMinorUnits(_boughtController.text) == null) {
      return false;
    }
    if (MoneyUtils.stringToMinorUnits(_sellingController.text) == null) {
      return false;
    }
    if (_workersController.text.trim().isNotEmpty &&
        MoneyUtils.stringToMinorUnits(_workersController.text) == null) {
      return false;
    }
    return _packRowsError == null;
  }

  /// A quantity row counts when a warehouse is chosen AND the Onhand field
  /// parses (a typed 0 is a valid association). Rows left completely empty
  /// are ignored.
  bool get _hasValidQtyRow {
    for (final row in _qtyRows) {
      if (row.storeId == null) continue;
      if (MoneyUtils.stringToMilliunits(row.qtyController.text) != null) {
        return true;
      }
    }
    return false;
  }

  bool get _step2Valid {
    if (_skuController.text.trim().isEmpty) return false;
    if (_editing) return true;
    if (MoneyUtils.stringToMilliunits(_reorderController.text) == null) {
      return false;
    }
    // Create: at least one warehouse row must be explicitly assigned.
    // A typed zero is a valid association and must be retained for store-delete integrity.
    return _hasValidQtyRow;
  }

  void _goNext() {
    setState(() {
      _step1Error = null;
      _step2Error = null;
      if (_step == 0) {
        if (!_step1Valid) {
          _step1Error = _validateStep1();
          return;
        }
        _autoGenerateSku();
      }
      if (_step < 1) _step++;
    });
  }

  void _goBack() {
    setState(() {
      if (_step > 0) _step--;
      _step1Error = _step2Error = null;
    });
  }

  String _validateStep1() {
    if (_nameController.text.trim().isEmpty) return 'Item name is required.';
    if (_effectiveUnit.isEmpty) return 'Choose or enter a unit.';
    if (_canSeeCosts &&
        MoneyUtils.stringToMinorUnits(_boughtController.text) == null) {
      return 'Bought price must be a non-negative amount.';
    }
    if (MoneyUtils.stringToMinorUnits(_sellingController.text) == null) {
      return 'Selling price must be a non-negative amount.';
    }
    if (_discountController.text.trim().isNotEmpty) {
      final discount = MoneyUtils.stringToMinorUnits(_discountController.text);
      if (discount == null) return 'Discount must be a non-negative amount.';
      if (discount > MoneyUtils.stringToMinorUnits(_sellingController.text)!) {
        return 'Discount cannot be above the selling price.';
      }
    }
    if (_workersController.text.trim().isNotEmpty &&
        MoneyUtils.stringToMinorUnits(_workersController.text) == null) {
      return "Workers' price must be a non-negative amount.";
    }
    return _packRowsError ?? 'Check the highlighted fields.';
  }

  Future<void> _loadExistingImages(String productId) async {
    final repository = widget.productImageRepository;
    if (repository == null) return;
    try {
      final images = await repository.listImages(productId);
      if (!mounted) return;
      setState(() {
        for (var i = 0; i < images.length && i < 5; i++) {
          _images[i] = images[i].imageData;
          _imageIds[i] = images[i].imageId;
        }
      });
    } catch (error) {
      _imageLoadFailed = true;
      if (!mounted) return;
      showResult(
        context,
        ok: false,
        title: 'Could not load product images',
        detail: friendlyError(error),
      );
    }
  }

  Future<void> _pickImage(int index) async {
    try {
      final picked = await ImagePicker().pickImage(
        source: ImageSource.gallery,
        maxWidth: 1600,
        maxHeight: 1600,
        imageQuality: 90,
      );
      if (picked == null) return;
      final bytes = await picked.readAsBytes();
      final encoded = await encodeProof(bytes);
      if (encoded == null || !mounted) return;
      setState(() {
        final isFirstImage = !_images.any((image) => image != null);
        _images[index] = encoded;
        _imageIds[index] ??= isFirstImage ? 'primary' : _uuid.v4();
      });
    } catch (_) {
      if (!mounted) return;
      showResult(
        context,
        ok: false,
        title: 'Could not read that image',
        detail: 'Could not read that image.',
      );
    }
  }

  void _removeImage(int index) {
    setState(() {
      final remaining = <({String data, String? id})>[];
      for (var i = 0; i < _images.length; i++) {
        if (i == index || _images[i] == null) continue;
        remaining.add((data: _images[i]!, id: _imageIds[i]));
      }
      for (var i = 0; i < 5; i++) {
        _images[i] = i < remaining.length ? remaining[i].data : null;
        _imageIds[i] = i < remaining.length ? remaining[i].id : null;
      }
    });
  }

  Future<void> _persistImages(String productId) async {
    await _existingImagesLoad;
    if (_imageLoadFailed) {
      throw StateError(
        'Existing product photos could not be loaded. Retry before saving to avoid removing them.',
      );
    }
    final repository = widget.productImageRepository;
    final selected = <ProductImage>[];
    for (var i = 0; i < _images.length; i++) {
      final data = _images[i];
      if (data == null) continue;
      final sortOrder = selected.length;
      final imageId = _imageIds[i] ?? (sortOrder == 0 ? 'primary' : _uuid.v4());
      selected.add(
        ProductImage(
          productId: productId,
          imageId: imageId,
          sortOrder: sortOrder,
          createdAt: DateTime.now().toUtc().toIso8601String(),
          imageData: data,
        ),
      );
      _imageIds[i] = imageId;
    }
    if (selected.isNotEmpty && repository == null) {
      throw StateError('Product image storage is unavailable.');
    }
    if (repository != null) {
      await repository.replaceImages(productId: productId, images: selected);
    }
  }

  Future<void> _createStoreAndReturn() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        backgroundColor: AppDesign.card,
        title: Text('New store', style: TextStyle(color: AppDesign.textHi)),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          style: TextStyle(color: AppDesign.textHi),
          decoration: InputDecoration(
            hintText: 'Store name',
            hintStyle: TextStyle(color: AppDesign.textFaint),
          ),
          onSubmitted: (v) => Navigator.pop(dialogContext, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text('Cancel', style: TextStyle(color: AppDesign.textLo)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: Text('Save', style: TextStyle(color: AppDesign.accent)),
          ),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    try {
      await widget.repository.createStore(name);
      final stores = await widget.repository.getStores();
      if (!mounted) return;
      setState(() {
        _stores = stores;
      });
    } catch (e) {
      if (!mounted) return;
      showResult(
        context,
        ok: false,
        title: 'Not saved',
        detail: friendlyError(e),
      );
    }
  }

  Future<void> _done() async {
    if (_saving) return;
    if (!_step2Valid) {
      setState(() {
        _step2Error = _editing ? 'Enter a valid SKU.' : 'Enter a valid reorder quantity and assign at least one store. Use 0 for a zero-stock association.';
      });
      return;
    }
    setState(() {
      _saving = true;
      _step2Error = null;
    });
    try {
      final now = DateTime.now();
      if (!_editing && _createdProductId != null) {
        await _persistImages(_createdProductId!);
        if (!mounted) return;
        widget.onFinished(true);
        return;
      }
      if (_editing) {
        final confirmed = await _confirmPackConversion();
        if (!confirmed) {
          if (!mounted) return;
          setState(() => _saving = false);
          return;
        }
        final existing = widget.existingProduct!;
        final productRepository = widget.productRepository;
        if (productRepository == null) {
          throw StateError(
            'Product editing is unavailable because no product repository was supplied.',
          );
        }
        final product = Product(
          id: existing.id,
          name: _nameController.text.trim(),
          code: _skuController.text.trim(),
          category: _effectiveCategory.isEmpty ? null : _effectiveCategory,
          weightText: existing.weightText,
          descriptionText: _descriptionController.text.trim().isEmpty
              ? null
              : _descriptionController.text.trim(),
          unit: _effectiveUnit,
          packUnits: _packUnits,
          discountPriceMinorUnits: MoneyUtils.stringToMinorUnits(_discountController.text),
        sellingPriceMinorUnits: MoneyUtils.stringToMinorUnits(
            _sellingController.text,
          )!,
          boughtPriceMinorUnits: _canSeeCosts
              ? MoneyUtils.stringToMinorUnits(_boughtController.text)!
              : existing.boughtPriceMinorUnits,
          workersPriceMinorUnits: MoneyUtils.stringToMinorUnits(
            _workersController.text,
          ) ?? 0,
          imageData: existing.imageData,
          imageId: existing.imageId,
          isActive: _isActive,
          createdAt: existing.createdAt,
          updatedAt: now,
        );
        await productRepository.update(
          product,
          actorUserId: widget.actorUserId,
        );
        await _persistImages(existing.id);
        if (!mounted) return;
        widget.onFinished(true);
        return;
      }

      final product = Product(
        id: _newId,
        name: _nameController.text.trim(),
        code: _skuController.text.trim(),
        category: _effectiveCategory.isEmpty ? null : _effectiveCategory,
        descriptionText: _descriptionController.text.trim().isEmpty
            ? null
            : _descriptionController.text.trim(),
        unit: _effectiveUnit,
        packUnits: _packUnits,
        discountPriceMinorUnits: MoneyUtils.stringToMinorUnits(_discountController.text),
        sellingPriceMinorUnits: MoneyUtils.stringToMinorUnits(
          _sellingController.text,
        )!,
        boughtPriceMinorUnits: _canSeeCosts
            ? MoneyUtils.stringToMinorUnits(_boughtController.text)!
            : 0,
        workersPriceMinorUnits: MoneyUtils.stringToMinorUnits(
          _workersController.text,
        ) ?? 0,
        imageData: _images.firstWhere(
          (image) => image != null,
          orElse: () => null,
        ),
        imageId: _images.indexWhere((image) => image != null) < 0
            ? null
            : (_imageIds[_images.indexWhere((image) => image != null)] ??
                  'primary'),
        isActive: true,
        createdAt: _openedAt,
        updatedAt: _openedAt,
      );

      // Quantities may be entered in any configured unit; each row carries
      // the label it was typed in and is converted through the product's
      // unit chain to smallest-unit stock milliunits.
      int toStockMilliunits(int enteredMilliunits, [int unitIndex = 0]) =>
          (enteredMilliunits * product.unitFactorMilliunitsAt(unitIndex) +
              500) ~/
          1000;

      // Spec: one Reorder Quantity applies to every added warehouse row and
      // is quoted in the biggest unit.
      final reorder = toStockMilliunits(
        MoneyUtils.stringToMilliunits(_reorderController.text) ?? 0,
      );
      final storeStocks = <MultiStoreStock>[];
      for (final row in _qtyRows) {
        final storeId = row.storeId;
        if (storeId == null) continue;
        final qty = MoneyUtils.stringToMilliunits(row.qtyController.text);
        if (qty == null) continue;
        final unitIndex = _unitIndexForLabel(row.billedUnitLabel, product);
        if (unitIndex < 0) {
          setState(() {
            _saving = false;
            _step2Error =
                'A quantity was entered in a unit that no longer exists. '
                'Fix the warehouse rows and try again.';
          });
          return;
        }
        storeStocks.add(
          MultiStoreStock(
            storeId: storeId,
            onHandMilliunits: toStockMilliunits(qty, unitIndex),
            reorderMilliunits: reorder,
          ),
        );
      }

      await widget.repository.createProductWithStockMulti(
        product: product,
        storeStocks: storeStocks,
      );
      _createdProductId = product.id;
      await _persistImages(product.id);

      if (!mounted) return;
      widget.onFinished(true);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _step2Error = _createdProductId == null
            ? friendlyError(error)
            : 'Product and opening stock are saved. Photo upload failed: $error. Press Done again to retry photos without creating a duplicate.';
      });
    }
  }

  /// Spec step titles: `Inventory Item` then `Units` — no stepper dots.
  static const _titles = ['Inventory Item', 'Units'];

  void _handleBack() {
    if (_saving) return;
    if (_step > 0) {
      _goBack();
    } else {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // System back must follow the same step rule as the app-bar button:
      // step 2 returns to step 1 instead of discarding the draft. While
      // saving, every pop is blocked.
      canPop: _step == 0 && !_saving,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _handleBack();
      },
      child: Scaffold(
        backgroundColor: AppDesign.bg,
        appBar: AppTopBar(title: _titles[_step], onBack: _handleBack),
        body: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                  child: _step == 0 ? _buildStep1() : _buildStep2(),
                ),
              ),
              _buildFooter(),
            ],
          ),
        ),
      ),
    );
  }

  /// Spec footer: step 1 shows a full-width navy `Next`; step 2 shows
  /// `Previous` (white pill, navy outline) beside `Finish` (green pill).
  Widget _buildFooter() {
    if (_step == 0) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
        child: GlowButton(
          label: 'Next',
          height: 50,
          onPressed: _saving ? null : _goNext,
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
      child: Row(
        children: [
          Expanded(
            child: _OutlinePillButton(
              label: 'Previous',
              onPressed: _saving ? null : _goBack,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            flex: 2,
            child: _FinishButton(
              saving: _saving,
              label: _createdProductId != null ? 'Retry photos' : 'Finish',
              onPressed: _saving ? null : _done,
            ),
          ),
        ],
      ),
    );
  }

  Widget _fieldLabel(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Text(
      text,
      style: TextStyle(
        color: AppDesign.textLo,
        fontSize: 12,
        fontWeight: FontWeight.w600,
      ),
    ),
  );

  Widget _textField({
    required TextEditingController controller,
    required String hint,
    TextInputType? keyboardType,
    List<TextInputFormatter>? inputFormatters,
    bool enabled = true,
    ValueChanged<String>? onChanged,
    int maxLines = 1,
  }) {
    return TextField(
      controller: controller,
      enabled: enabled,
      onChanged: onChanged,
      maxLines: maxLines,
      keyboardType: keyboardType,
      inputFormatters: inputFormatters,
      style: TextStyle(color: AppDesign.textHi, fontSize: 15),
      decoration: InputDecoration(
        hintText: hint,
        hintStyle: TextStyle(color: AppDesign.textFaint),
        filled: true,
        fillColor: AppDesign.cardSoft,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppDesign.radiusCardSm),
          borderSide: BorderSide(color: AppDesign.stroke),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppDesign.radiusCardSm),
          borderSide: BorderSide(color: AppDesign.stroke),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppDesign.radiusCardSm),
          borderSide: BorderSide(color: AppDesign.accent, width: 1.5),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 14,
        ),
      ),
    );
  }

  Widget _errorText(String? error) {
    if (error == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Text(
        error,
        style: TextStyle(color: AppDesign.danger, fontSize: 12.5),
      ),
    );
  }

  /// Unit autocomplete suggestions: every unit already in the catalogue
  /// plus the built-in defaults (free text is always allowed).
  List<String> get _unitOptions =>
      <String>{..._existingUnits, ..._defaultUnits}.toList()..sort();

  /// Spec step 1 `Inventory Item`: Upload Image button + thumbnails, then
  /// Product Name | Unit Type and Bought Price | Selling Price in two
  /// side-by-side rows. Edit mode adds the Status dropdown below prices.
  Widget _buildStep1() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _fieldLabel('Pictures (up to 5)'),
        const SizedBox(height: 8),
        _buildUploadImageButton(),
        if (_images.any((i) => i != null)) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (var i = 0; i < _images.length; i++)
                if (_images[i] != null) _buildImageThumb(i),
            ],
          ),
        ],
        const SizedBox(height: 20),

        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _fieldLabel('Product Name *'),
                  _textField(
                    controller: _nameController,
                    hint: 'Enter product name',
                    onChanged: (_) => setState(() {}),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _fieldLabel('Unit Type *'),
                  _SuggestionField(
                    controller: _unitController,
                    hint: 'Enter unit type',
                    options: _unitOptions,
                    onChanged: (_) => setState(() {}),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),

        _buildPricesCard(),
        const SizedBox(height: 16),
        _fieldLabel('Smaller Units (optional)'),
        const SizedBox(height: 8),
        for (var i = 0; i < _packRows.length; i++) _buildPackRow(i),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () => setState(() => _packRows.add(_PackUnitRow())),
            icon: Icon(CupertinoIcons.add, size: 14, color: AppDesign.accent),
            label: Text(
              'Add smaller unit',
              style: TextStyle(
                color: AppDesign.accent,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 36),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ),
        if (_editing) ...[
          const SizedBox(height: 16),
          _fieldLabel('Status'),
          _buildStatusDropdown(),
        ],
        const SizedBox(height: 16),
        _fieldLabel('Description (optional)'),
        _textField(
          controller: _descriptionController,
          hint: 'Product details',
          maxLines: 3,
          onChanged: (_) => setState(() {}),
        ),
        _errorText(_step1Error),
      ],
    );
  }

  /// One sub-unit row: unit label, how many of it fit inside the unit
  /// above, and a remove button. "Contains" is stored as per-parent
  /// milliunits — the same number the sale line's deduction factor uses.
  Widget _priceField(
    String label,
    TextEditingController controller,
    String hint,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _fieldLabel(label),
        _textField(
          controller: controller,
          hint: hint,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [
            if (controller != _discountController)
              FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
          ],
          onChanged: (_) => setState(() {}),
        ),
        if (controller == _discountController && controller.text.trim().isNotEmpty &&
            MoneyUtils.stringToMinorUnits(controller.text) == null)
          _errorText('Discount must be a non-negative amount.')
        else if (controller == _discountController &&
            (MoneyUtils.stringToMinorUnits(controller.text) ?? 0) >
            (MoneyUtils.stringToMinorUnits(_sellingController.text) ?? 0))
          _errorText('Discount cannot be above the selling price.'),
      ],
    );
  }

  /// "Prices for 1 {biggest unit}" card: bought (cost permission only),
  /// selling and workers' price side by side, plus a scaled line for the
  /// smallest unit so the owner sees what one piece sells for.
  Widget _buildPricesCard() {
    final unit = _unitController.text.trim().isEmpty
        ? 'unit'
        : _unitController.text.trim();
    final fields = <Widget>[
      if (_canSeeCosts)
        _priceField('Bought Price *', _boughtController, 'Bought price'),
      _priceField('Selling Price *', _sellingController, 'Selling price'),
      _priceField('Discount', _discountController, 'Discount price'),
      _priceField("Workers' Price", _workersController, "Workers' price"),
    ];
    final preview = _scaledPreview();
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Prices for 1 $unit',
            key: const ValueKey('wizard_prices_title'),
            style: TextStyle(
              color: AppDesign.textHi,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 10),
          LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.maxWidth < 420) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < fields.length; i++) ...[
                      if (i > 0) const SizedBox(height: 10),
                      fields[i],
                    ],
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < fields.length; i++) ...[
                    if (i > 0) const SizedBox(width: 12),
                    Expanded(child: fields[i]),
                  ],
                ],
              );
            },
          ),
          if (preview != null) ...[
            const SizedBox(height: 10),
            Text(
              preview,
              key: const ValueKey('wizard_scaled_preview'),
              style: TextStyle(
                color: AppDesign.textLo,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// One line for the smallest unit: what it sells for, its share of the
  /// workers' price and (cost permission only) its margin. Null while the
  /// prices or the smaller units are not filled in yet.
  String? _scaledPreview() {
    final sell = MoneyUtils.stringToMinorUnits(_sellingController.text);
    if (sell == null) return null;
    var factor = 1.0;
    String? smallest;
    int? ownPrice;
    for (final row in _packRows) {
      final name = row.unitController.text.trim();
      final contains = double.tryParse(row.containsController.text.trim());
      if (name.isEmpty || contains == null || contains <= 0) break;
      factor *= contains;
      smallest = name;
      ownPrice = MoneyUtils.stringToMinorUnits(row.priceController.text);
    }
    if (smallest == null || factor <= 1) return null;
    final unitSell = ownPrice ?? (sell / factor).round();
    final parts = <String>['1 $smallest sells ${MoneyUtils.formatBr(unitSell)}'];
    final workers = MoneyUtils.stringToMinorUnits(_workersController.text);
    if (workers != null && workers > 0) {
      parts.add(
        "Workers' price ${MoneyUtils.formatBr((workers / factor).round())}",
      );
    }
    final bought = MoneyUtils.stringToMinorUnits(_boughtController.text);
    if (_canSeeCosts && bought != null) {
      parts.add(
        'Margin ${MoneyUtils.formatBr(unitSell - (bought / factor).round())}',
      );
    }
    return parts.join('  ·  ');
  }

  Widget _buildPackRow(int index) {
    final row = _packRows[index];
    // The parent is the unit directly above: the product's main unit for
    // the first row, otherwise the previous row's label.
    final parent = index == 0
        ? (_effectiveUnit.isEmpty ? 'unit' : _effectiveUnit)
        : (_packRows[index - 1].unitController.text.trim().isEmpty
              ? 'unit'
              : _packRows[index - 1].unitController.text.trim());
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 2,
                child: _textField(
                  controller: row.unitController,
                  hint: 'e.g. Piece',
                  onChanged: (_) => setState(() {}),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _textField(
                  controller: row.containsController,
                  hint: 'Qty',
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
                  ],
                  onChanged: (_) => setState(() {}),
                ),
              ),
              const SizedBox(width: 6),
              Padding(
                padding: const EdgeInsets.only(top: 14),
                child: Text(
                  'per $parent',
                  style: TextStyle(color: AppDesign.textLo, fontSize: 12.5),
                ),
              ),
              IconButton(
                onPressed: () {
                  // By row, not by place: a second quick tap must not take
                  // the next row.
                  if (!_packRows.remove(row)) return;
                  row.unitController.dispose();
                  row.containsController.dispose();
                  row.priceController.dispose();
                  setState(() {});
                },
                icon: Icon(
                  CupertinoIcons.trash,
                  size: 18,
                  color: AppDesign.danger,
                ),
                tooltip: 'Remove smaller unit',
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
          const SizedBox(height: 6),
          _textField(
            controller: row.priceController,
            hint:
                'Price per ${row.unitController.text.trim().isEmpty ? 'unit' : row.unitController.text.trim()} (optional — auto)',
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
            ],
            onChanged: (_) => setState(() {}),
          ),
          if (row.priceController.text.trim().isEmpty) ...[
            const SizedBox(height: 4),
            Builder(
              builder: (_) {
                final hint = _derivedPriceHint(index);
                if (hint == null) return const SizedBox.shrink();
                return Text(
                  hint,
                  style: TextStyle(color: AppDesign.textFaint, fontSize: 11.5),
                );
              },
            ),
          ],
        ],
      ),
    );
  }

  /// Spec edit-only Status dropdown: green check `Active` / red cross
  /// `Inactive`, colored text on the selected option.
  Widget _buildStatusDropdown() {
    return Builder(
      builder: (anchorContext) => Pressable(
        onTap: () async {
          final picked = await showAnchoredPanel<bool>(
            context: anchorContext,
            panelBuilder: (panelContext, close) => AnchoredOptionsPanel<bool>(
              options: [
                AnchoredOption(
                  value: true,
                  title: 'Active',
                  color: AppDesign.success,
                  leading: Icon(
                    CupertinoIcons.checkmark_circle_fill,
                    size: 16,
                    color: AppDesign.success,
                  ),
                  selected: _isActive,
                ),
                AnchoredOption(
                  value: false,
                  title: 'Inactive',
                  color: AppDesign.danger,
                  leading: Icon(
                    CupertinoIcons.xmark_circle_fill,
                    size: 16,
                    color: AppDesign.danger,
                  ),
                  selected: !_isActive,
                ),
              ],
              close: close,
            ),
          );
          if (picked != null) setState(() => _isActive = picked);
        },
        child: Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: AppDesign.cardSoft,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppDesign.stroke),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                _isActive
                    ? CupertinoIcons.checkmark_circle_fill
                    : CupertinoIcons.xmark_circle_fill,
                size: 16,
                color: _isActive ? AppDesign.success : AppDesign.danger,
              ),
              const SizedBox(width: 8),
              Text(
                _isActive ? 'Active' : 'Inactive',
                style: TextStyle(
                  color: _isActive ? AppDesign.success : AppDesign.danger,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 6),
              Icon(
                CupertinoIcons.chevron_down,
                size: 14,
                color: AppDesign.textLo,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Spec "Upload Image" button: full-width, white fill, navy outline,
  /// image icon. Fills the first empty of the five image slots.
  Widget _buildUploadImageButton() {
    return Pressable(
      onTap: _saving ? null : _pickFirstImage,
      child: Container(
        height: 48,
        decoration: BoxDecoration(
          color: AppDesign.card,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppDesign.textHi),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(CupertinoIcons.photo, size: 18, color: AppDesign.textHi),
            const SizedBox(width: 8),
            Text(
              'Upload Image',
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _pickFirstImage() {
    final index = _images.indexWhere((i) => i == null);
    if (index < 0) return; // all five slots full
    _pickImage(index);
  }

  Widget _buildImageThumb(int index) {
    final image = _images[index]!;
    return Stack(
      children: [
        Container(
          width: 72,
          height: 72,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppDesign.stroke),
            image: DecorationImage(
              image: MemoryImage(base64Decode(image)),
              fit: BoxFit.cover,
              onError: (_, _) {}, // a broken picture stays an empty frame
            ),
          ),
        ),
        Positioned(
          right: 0,
          top: 0,
          child: InkWell(
            onTap: () => _removeImage(index),
            borderRadius: BorderRadius.circular(12),
            child: Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppDesign.danger.withValues(alpha: 0.9),
              ),
              child: const Icon(
                CupertinoIcons.xmark,
                size: 12,
                color: Colors.white,
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Spec step 2 `Units`: collapsible "Additional Information" panel
  /// (Product No + Reorder Quantity | Category), then "Added Quantities"
  /// warehouse/on-hand rows.
  Widget _buildStep2() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Additional Information — expandable panel per spec
        Pressable(
          onTap: () => setState(
            () => _additionalInfoExpanded = !_additionalInfoExpanded,
          ),
          child: Container(
            height: 44,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: AppDesign.cardSoft,
              borderRadius: BorderRadius.circular(AppDesign.radiusPill),
              border: Border.all(color: AppDesign.stroke),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Additional Information',
                  style: TextStyle(
                    color: AppDesign.textHi,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
                const SizedBox(width: 6),
                Icon(
                  _additionalInfoExpanded
                      ? CupertinoIcons.chevron_up
                      : CupertinoIcons.chevron_down,
                  size: 14,
                  color: AppDesign.textLo,
                ),
              ],
            ),
          ),
        ),
        if (_additionalInfoExpanded) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AppDesign.card,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppDesign.stroke),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _fieldLabel('Product No *'),
                Row(
                  children: [
                    Expanded(
                      child: _textField(
                        controller: _skuController,
                        hint: 'SKU',
                        enabled: _editing,
                      ),
                    ),
                    if (!_editing) ...[
                      const SizedBox(width: 8),
                      Pressable(
                        onTap: _refreshSku,
                        child: Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: AppDesign.cardSoft,
                            border: Border.all(color: AppDesign.stroke),
                          ),
                          child: Icon(
                            CupertinoIcons.arrow_clockwise,
                            size: 18,
                            color: AppDesign.accent,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 14),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _fieldLabel(
                            'Reorder Quantity${_effectiveUnit.isEmpty ? '' : ' ($_effectiveUnit)'} *',
                          ),
                          _textField(
                            controller: _reorderController,
                            hint: 'Enter reorder qua...',
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            inputFormatters: [
                              FilteringTextInputFormatter.allow(
                                RegExp(r'[\d.,]'),
                              ),
                            ],
                            onChanged: (_) => setState(() {}),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _fieldLabel('Category'),
                          _SuggestionField(
                            controller: _categoryController,
                            hint: 'Leave empty for Others',
                            options: _existingCategories,
                            onChanged: (_) => setState(() {}),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 20),

        // Added Quantities — warehouse / onhand rows
        _fieldLabel('Added Quantities'),
        if (!_editing && _stores.isEmpty)
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: AppDesign.card,
              borderRadius: BorderRadius.circular(AppDesign.radiusCard),
              border: Border.all(color: AppDesign.stroke),
            ),
            child: Column(
              children: [
                Text(
                  'No stores yet. Create one first — your product details are kept.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppDesign.textLo, fontSize: 13),
                ),
                const SizedBox(height: 12),
                GlowButton(
                  label: 'Create a store',
                  height: 44,
                  expanded: false,
                  onPressed: _createStoreAndReturn,
                ),
              ],
            ),
          )
        else ...[
          // Column headings per spec
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Warehouse',
                    style: TextStyle(
                      color: AppDesign.textFaint,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                SizedBox(
                  width: 120,
                  child: Text(
                    'Onhand${_effectiveUnit.isEmpty ? '' : ' ($_effectiveUnit)'}',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      color: AppDesign.textFaint,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 40),
              ],
            ),
          ),
          const SizedBox(height: 6),
          if (_qtyRows.isEmpty && _editing)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'This product has no stock rows yet. Catalog changes are '
                'saved; per-store stock is tracked in Store Inventory.',
                style: TextStyle(color: AppDesign.textLo, fontSize: 13),
              ),
            )
          else
            for (var i = 0; i < _qtyRows.length; i++) ...[
              _buildQtyRow(_qtyRows[i]),
              if (i < _qtyRows.length - 1) const SizedBox(height: 10),
            ],
          if (!_editing &&
              _stores.any((s) => !_qtyRows.any((r) => r.storeId == s.id))) ...[
            const SizedBox(height: 10),
            _buildAddQuantityButton(),
          ],
        ],
        _errorText(_step2Error),
      ],
    );
  }

  /// Spec "Add Quantity of Warehouse": light-green outlined button that
  /// appends a warehouse/on-hand row.
  Widget _buildAddQuantityButton() {
    return Pressable(
      onTap: () => setState(() {
        _qtyRows.add(_StoreQtyRow());
      }),
      child: Container(
        height: 46,
        decoration: BoxDecoration(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppDesign.success),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(CupertinoIcons.add, size: 16, color: AppDesign.success),
            const SizedBox(width: 6),
            Text(
              'Add Quantity of Warehouse',
              style: TextStyle(
                color: AppDesign.success,
                fontSize: 13,
                fontWeight: FontWeight.w600,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// One spec row: `Select Warehouse` dropdown | Onhand numeric input |
  /// round trash button. Edit mode renders the stocked stores read-only.
  Widget _buildQtyRow(_StoreQtyRow row) {
    if (_editing) {
      final store =
          row.store ?? _stores.where((s) => s.id == row.storeId).firstOrNull;
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: AppDesign.card,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppDesign.stroke),
        ),
        child: Row(
          children: [
            Icon(CupertinoIcons.bag, size: 16, color: AppDesign.textLo),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                store?.name ?? row.storeId ?? '—',
                style: TextStyle(
                  color: AppDesign.textHi,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Text(
              row.qtyController.text.isEmpty ? '0.0' : row.qtyController.text,
              style: TextStyle(color: AppDesign.textLo, fontSize: 13),
            ),
          ],
        ),
      );
    }

    final available = _availableStoresFor(row);
    final selectedStore = _stores.where((s) => s.id == row.storeId).firstOrNull;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: Row(
        children: [
          // Warehouse dropdown
          Builder(
            builder: (anchorContext) => Pressable(
              onTap: () async {
                final picked = await showAnchoredPanel<String>(
                  context: anchorContext,
                  panelBuilder: (panelContext, close) =>
                      AnchoredOptionsPanel<String>(
                        options: [
                          for (final s in available)
                            AnchoredOption(
                              value: s.id,
                              title: s.name,
                              selected: s.id == row.storeId,
                            ),
                        ],
                        close: close,
                      ),
                );
                if (picked != null) setState(() => row.storeId = picked);
              },
              child: Container(
                height: 40,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: AppDesign.cardSoft,
                  borderRadius: BorderRadius.circular(AppDesign.radiusPill),
                  border: Border.all(color: AppDesign.stroke),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(CupertinoIcons.bag, size: 14, color: AppDesign.textLo),
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 140),
                      child: Text(
                        selectedStore?.name ?? 'Select Warehouse',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: selectedStore == null
                              ? AppDesign.textFaint
                              : AppDesign.textHi,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      CupertinoIcons.chevron_down,
                      size: 12,
                      color: AppDesign.textLo,
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          // Onhand input — the unit picker beside it chooses which
          // configured unit the quantity is quoted in.
          Expanded(
            child: _textField(
              controller: row.qtyController,
              hint: '0.0',
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
              ],
              onChanged: (_) => setState(() {}),
            ),
          ),
          if (_entryUnitLabels.length > 1) ...[
            const SizedBox(width: 8),
            _buildQtyUnitPicker(row),
          ] else if (_effectiveUnit.isNotEmpty) ...[
            const SizedBox(width: 8),
            Text(
              _effectiveUnit,
              style: TextStyle(color: AppDesign.textLo, fontSize: 12.5),
            ),
          ],
          const SizedBox(width: 10),
          // Trash removes the row
          Pressable(
            onTap: () => setState(() {
              _qtyRows.remove(row);
              row.dispose();
            }),
            child: Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppDesign.danger.withValues(alpha: 0.12),
              ),
              child: Icon(
                CupertinoIcons.trash,
                size: 15,
                color: AppDesign.danger,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Resolves a quantity row's unit label to its chain index on [product]:
  /// 0 is the biggest unit, 1..n map onto `packUnits` in order. Returns -1
  /// when the label no longer matches any configured unit.
  static int _unitIndexForLabel(String? label, Product product) {
    if (label == null || label == product.unit) return 0;
    for (var i = 0; i < product.packUnits.length; i++) {
      if (product.packUnits[i].unit == label) return i + 1;
    }
    return -1;
  }

  /// Compact unit picker for a create-mode quantity row. Only rendered
  /// when the product has more than one sellable/stock-entry unit.
  Widget _buildQtyUnitPicker(_StoreQtyRow row) {
    final labels = _entryUnitLabels;
    final selected = row.billedUnitLabel ?? labels.first;
    return Builder(
      builder: (anchorContext) => Pressable(
        onTap: () async {
          final picked = await showAnchoredPanel<String>(
            context: anchorContext,
            panelBuilder: (panelContext, close) => AnchoredOptionsPanel<String>(
              options: [
                for (final label in labels)
                  AnchoredOption(
                    value: label,
                    title: label,
                    selected: label == selected,
                  ),
              ],
              close: close,
            ),
          );
          if (picked != null) setState(() => row.billedUnitLabel = picked);
        },
        child: Container(
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: AppDesign.cardSoft,
            borderRadius: BorderRadius.circular(AppDesign.radiusPill),
            border: Border.all(color: AppDesign.stroke),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                selected,
                style: TextStyle(color: AppDesign.textHi, fontSize: 12.5),
              ),
              const SizedBox(width: 4),
              Icon(
                CupertinoIcons.chevron_down,
                size: 12,
                color: AppDesign.textLo,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Regenerates the SKU (create mode only — the field is read-only-free
  /// in edit, so the refresh button is not shown there).
  void _refreshSku() {
    if (_editing || !_skuCounterReady) return;
    setState(() {
      _nextSkuNumber++;
      _skuController.text = 'SKU-${_nextSkuNumber.toString().padLeft(5, '0')}';
    });
  }
}

/// One editable warehouse/on-hand row in the "Added Quantities" section.
class _StoreQtyRow {
  String? storeId;
  final Store? store;
  final TextEditingController qtyController = TextEditingController();

  /// Unit label the quantity is quoted in; null means the biggest unit.
  String? billedUnitLabel;

  _StoreQtyRow({this.storeId, this.store});

  void dispose() => qtyController.dispose();
}

/// One editable pack-unit row in the wizard: the pack label plus how many
/// base units it contains (parsed through [MoneyUtils.stringToMilliunits],
/// which yields exactly the factor the sale line stores).
class _PackUnitRow {
  final TextEditingController unitController = TextEditingController();
  final TextEditingController containsController = TextEditingController();

  /// Optional sell price per this unit; empty means "derive from the
  /// biggest unit's price".
  final TextEditingController priceController = TextEditingController();

  void dispose() {
    unitController.dispose();
    containsController.dispose();
    priceController.dispose();
  }
}

/// White pill with a navy outline — the spec's `Previous` button.
class _OutlinePillButton extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;

  const _OutlinePillButton({required this.label, this.onPressed});

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    return Pressable(
      onTap: onPressed,
      child: Container(
        height: 50,
        decoration: BoxDecoration(
          color: AppDesign.card,
          borderRadius: BorderRadius.circular(AppDesign.radiusButton),
          border: Border.all(color: AppDesign.textHi),
        ),
        child: Center(
          child: Opacity(
            opacity: enabled ? 1 : 0.5,
            child: Text(
              label,
              style: TextStyle(
                color: AppDesign.textHi,
                fontWeight: FontWeight.w700,
                fontSize: 15,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Green `Finish` pill; while saving it greys out with a spinner (spec).
class _FinishButton extends StatelessWidget {
  final bool saving;
  final String label;
  final VoidCallback? onPressed;

  const _FinishButton({
    required this.saving,
    required this.label,
    this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Pressable(
      onTap: onPressed,
      child: Container(
        height: 50,
        decoration: BoxDecoration(
          color: saving ? AppDesign.cardSoft : AppDesign.success,
          borderRadius: BorderRadius.circular(AppDesign.radiusButton),
        ),
        child: Center(
          child: saving
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CupertinoActivityIndicator(
                      color: AppDesign.textHi,
                      radius: 9,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Saving…',
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontWeight: FontWeight.w700,
                        fontSize: 15,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ],
                )
              : Text(
                  label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 15,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
        ),
      ),
    );
  }
}

/// Text field with a suggestion popup — the spec's autocomplete for
/// Unit Type and Category (Amharic input is free text; suggestions only
/// help). Options appear while the field is focused and the query matches.
class _SuggestionField extends StatefulWidget {
  final TextEditingController controller;
  final String hint;
  final List<String> options;
  final ValueChanged<String>? onChanged;

  const _SuggestionField({
    required this.controller,
    required this.hint,
    required this.options,
    this.onChanged,
  });

  @override
  State<_SuggestionField> createState() => _SuggestionFieldState();
}

class _SuggestionFieldState extends State<_SuggestionField> {
  final _focusNode = FocusNode();
  bool _showSuggestions = false;

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(() {
      setState(() => _showSuggestions = _focusNode.hasFocus);
    });
  }

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  List<String> get _matches {
    final q = widget.controller.text.trim().toLowerCase();
    if (q.isEmpty) return const [];
    return widget.options
        .where((o) => o.toLowerCase().contains(q))
        .take(6)
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final matches = _showSuggestions ? _matches : const <String>[];
    // One tap region: a press on a suggestion must not take the field's focus,
    // or the list closes under the finger.
    return TextFieldTapRegion(child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: widget.controller,
          focusNode: _focusNode,
          onChanged: (v) {
            setState(() {});
            widget.onChanged?.call(v);
          },
          style: TextStyle(color: AppDesign.textHi, fontSize: 15),
          decoration: InputDecoration(
            hintText: widget.hint,
            hintStyle: TextStyle(color: AppDesign.textFaint),
            filled: true,
            fillColor: AppDesign.cardSoft,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(AppDesign.radiusCardSm),
              borderSide: BorderSide(color: AppDesign.stroke),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(AppDesign.radiusCardSm),
              borderSide: BorderSide(color: AppDesign.stroke),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(AppDesign.radiusCardSm),
              borderSide: BorderSide(color: AppDesign.accent, width: 1.5),
            ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 14,
            ),
          ),
        ),
        if (matches.isNotEmpty)
          Container(
            margin: const EdgeInsets.only(top: 4),
            constraints: const BoxConstraints(maxHeight: 180),
            decoration: BoxDecoration(
              color: AppDesign.card,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppDesign.stroke),
              boxShadow: AppDesign.cardShadow(),
            ),
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final option in matches)
                  InkWell(
                    onTap: () {
                      widget.controller.text = option;
                      _focusNode.unfocus();
                      setState(() {});
                      widget.onChanged?.call(option);
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 11,
                      ),
                      child: Text(
                        option,
                        style: TextStyle(
                          color: AppDesign.textHi,
                          fontSize: 13.5,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
      ],
    ));
  }
}
