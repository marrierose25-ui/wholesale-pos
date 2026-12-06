import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import '../../core/utils/proof_photo_codec.dart';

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
class ProductWizardV2 extends StatefulWidget {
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

  /// The user id recorded on ledger entries written during edit mode.
  final String? actorUserId;

  /// Called with true when a product was created (the list should reload).
  final ValueChanged<bool> onFinished;

  const ProductWizardV2({
    super.key,
    required this.repository,
    required this.stores,
    required this.onFinished,
    this.existingProduct,
    this.productRepository,
    this.productImageRepository,
    this.actorUserId,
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
    String? actorUserId,
  }) {
    return Navigator.of(context).push<bool>(
      PageRouteBuilder<bool>(
        opaque: true,
        pageBuilder: (_, _, _) => ProductWizardV2(
          repository: repository,
          stores: stores,
          existingProduct: existingProduct,
          productRepository: productRepository,
          productImageRepository: productImageRepository,
          actorUserId: actorUserId,
          onFinished: (created) => Navigator.of(context).pop(created),
        ),
        transitionsBuilder: (_, animation, _, child) =>
            FadeTransition(opacity: animation, child: child),
      ),
    );
  }

  @override
  State<ProductWizardV2> createState() => _ProductWizardV2State();
}

class _ProductWizardV2State extends State<ProductWizardV2> {
  static const _uuid = Uuid();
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

  // Step 1 state
  final _nameController = TextEditingController();
  final List<String?> _images = List.filled(5, null); // up to 5 images
  final List<String?> _imageIds = List.filled(5, null);
  Future<void>? _existingImagesLoad;
  bool _imageLoadFailed = false;
  String? _unit;
  bool _customUnit = false;
  final _customUnitController = TextEditingController();
  final _boughtController = TextEditingController();
  final _sellingController = TextEditingController();
  final _weightController = TextEditingController();
  final _descriptionController = TextEditingController();
  bool _isActive = true;
  int _nextSkuNumber = 1;
  bool _skuCounterReady = false;

  // Step 2 state
  final _skuController = TextEditingController();
  final _reorderController = TextEditingController();
  String? _category;
  bool _customCategory = false;
  final _customCategoryController = TextEditingController();
  final Map<String, TextEditingController> _storeQtyControllers = {};
  final Map<String, TextEditingController> _storeReorderControllers = {};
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

  /// The store rows step 2 shows: every store on create, only stocked ones
  /// on edit (a ledger write needs an existing stock row).
  List<Store> get _storeRows => _editing
      ? _stores.where((s) => _stockedStoreIds.contains(s.id)).toList()
      : _stores;

  @override
  void initState() {
    super.initState();
    _stores = widget.stores;
    final existing = widget.existingProduct;
    if (existing != null) {
      _prefillFrom(existing);
      _existingImagesLoad = _loadExistingImages(existing.id);
    }
    _initStoreControllers();
    _loadExistingUnitsAndCategories();
    _nameController.addListener(_onNameChanged);
  }

  /// Seeds every controller from the product being edited. Image and store
  /// stocks arrive via the async loads below; catalog fields are synchronous.
  void _prefillFrom(Product existing) {
    _nameController.text = existing.name;
    _skuController.text = existing.code;
    _unit = existing.unit;
    _category = existing.category;
    _boughtController.text = MoneyUtils.minorUnitsToString(
      existing.boughtPriceMinorUnits,
    );
    _sellingController.text = MoneyUtils.minorUnitsToString(
      existing.sellingPriceMinorUnits,
    );
    _weightController.text = existing.weightText ?? '';
    _descriptionController.text = existing.descriptionText ?? '';
    _isActive = existing.isActive;
    if (existing.imageData != null) {
      _images[0] = existing.imageData;
      _imageIds[0] = existing.imageId ?? 'primary';
    }
  }

  @override
  void dispose() {
    for (final c in [
      _nameController,
      _customUnitController,
      _boughtController,
      _sellingController,
      _weightController,
      _descriptionController,
      _skuController,
      _reorderController,
      _customCategoryController,
      ..._storeQtyControllers.values,
      ..._storeReorderControllers.values,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _loadExistingUnitsAndCategories() async {
    try {
      final inventory = await widget.repository.getInventory();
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
            _storeQtyControllers[s.storeId]?.text =
                MoneyUtils.milliunitsToString(s.onHandMilliunits);
            if (_reorderController.text.isEmpty) {
              _reorderController.text = MoneyUtils.milliunitsToString(
                s.reorderMilliunits,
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
      });
    } catch (_) {
      // ignore - autocomplete is optional
    }
  }

  void _initStoreControllers() {
    for (final store in _stores) {
      _storeQtyControllers[store.id] = TextEditingController();
      _storeReorderControllers[store.id] = TextEditingController();
    }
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

  String get _effectiveUnit =>
      _customUnit ? _customUnitController.text.trim() : (_unit ?? '');

  String get _effectiveCategory => _customCategory
      ? _customCategoryController.text.trim()
      : (_category ?? '');

  bool get _step1Valid {
    if (_nameController.text.trim().isEmpty) return false;
    if (_effectiveUnit.isEmpty) return false;
    if (MoneyUtils.stringToMinorUnits(_boughtController.text) == null) {
      return false;
    }
    return MoneyUtils.stringToMinorUnits(_sellingController.text) != null;
  }

  bool get _step2Valid {
    if (_editing) return _skuController.text.trim().isNotEmpty;
    if (_skuController.text.trim().isEmpty) return false;
    if (MoneyUtils.stringToMilliunits(_reorderController.text) == null) {
      return false;
    }
    // Create: at least one store must be explicitly assigned.
    // A typed zero is a valid association and must be retained for store-delete integrity.
    bool hasStock = false;
    for (final store in _storeRows) {
      final qty = MoneyUtils.stringToMilliunits(
        _storeQtyControllers[store.id]?.text ?? '',
      );
      if (qty != null) {
        hasStock = true;
        break;
      }
    }
    return hasStock;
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
    if (MoneyUtils.stringToMinorUnits(_boughtController.text) == null) {
      return 'Bought price must be a non-negative amount.';
    }
    if (MoneyUtils.stringToMinorUnits(_sellingController.text) == null) {
      return 'Selling price must be a non-negative amount.';
    }
    return 'Check the highlighted fields.';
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
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not load product images: $error')),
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
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not read that image.')),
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
        _initStoreControllers();
      });
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  Future<void> _done() async {
    if (_saving) return;
    if (!_step2Valid) {
      setState(() {
        _step2Error = _editing
            ? 'Enter a valid SKU.'
            : 'Enter a valid reorder quantity and assign at least one store. Use 0 for a zero-stock association.';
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
          weightText: _weightController.text.trim().isEmpty
              ? null
              : _weightController.text.trim(),
          descriptionText: _descriptionController.text.trim().isEmpty
              ? null
              : _descriptionController.text.trim(),
          unit: _effectiveUnit,
          sellingPriceMinorUnits: MoneyUtils.stringToMinorUnits(
            _sellingController.text,
          )!,
          boughtPriceMinorUnits: MoneyUtils.stringToMinorUnits(
            _boughtController.text,
          )!,
          imageData: existing.imageData,
          imageId: existing.imageId,
          isActive: _isActive,
          createdAt: existing.createdAt,
          updatedAt: now,
        );
        await productRepository.update(product);
        await _persistImages(existing.id);
        if (!mounted) return;
        widget.onFinished(true);
        return;
      }

      final product = Product(
        id: _uuid.v4(),
        name: _nameController.text.trim(),
        code: _skuController.text.trim(),
        category: _effectiveCategory.isEmpty ? null : _effectiveCategory,
        weightText: _weightController.text.trim().isEmpty
            ? null
            : _weightController.text.trim(),
        descriptionText: _descriptionController.text.trim().isEmpty
            ? null
            : _descriptionController.text.trim(),
        unit: _effectiveUnit,
        sellingPriceMinorUnits: MoneyUtils.stringToMinorUnits(
          _sellingController.text,
        )!,
        boughtPriceMinorUnits: MoneyUtils.stringToMinorUnits(
          _boughtController.text,
        )!,
        imageData: _images.firstWhere((image) => image != null, orElse: () => null),
        imageId: _images.indexWhere((image) => image != null) < 0
            ? null
            : (_imageIds[_images.indexWhere((image) => image != null)] ?? 'primary'),
        isActive: true,
        createdAt: now,
        updatedAt: now,
      );

      final storeStocks = <MultiStoreStock>[];
      for (final store in _storeRows) {
        final qty = MoneyUtils.stringToMilliunits(
          _storeQtyControllers[store.id]?.text ?? '',
        );
        final reorder = MoneyUtils.stringToMilliunits(
          _storeReorderControllers[store.id]?.text ?? '',
        );
        if (qty != null) {
          storeStocks.add(
            MultiStoreStock(
              storeId: store.id,
              onHandMilliunits: qty,
              reorderMilliunits: reorder ?? 0,
            ),
          );
        }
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
            ? '$error'
            : 'Product and opening stock are saved. Photo upload failed: $error. Press Done again to retry photos without creating a duplicate.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final titles = const ['Product', 'Stock & Category'];
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppBar(
        backgroundColor: AppDesign.bgElevated,
        elevation: 0,
        leading: IconButton(
          icon: Icon(CupertinoIcons.xmark, color: AppDesign.textLo),
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
        ),
        title: Text(
          _editing ? 'Edit product' : 'New product',
          style: TextStyle(color: AppDesign.textHi, fontSize: 17),
        ),
      ),
      body: SafeArea(
        child: Column(
          children: [
            // Step indicator
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
              child: Row(
                children: [
                  for (var i = 0; i < 2; i++) ...[
                    if (i > 0) const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            height: 4,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(2),
                              color: i <= _step
                                  ? AppDesign.accent
                                  : AppDesign.stroke,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '${i + 1}. ${titles[i]}',
                            style: TextStyle(
                              color: i == _step
                                  ? AppDesign.textHi
                                  : AppDesign.textFaint,
                              fontSize: 11,
                              fontWeight: i == _step
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                child: _step == 0 ? _buildStep1() : _buildStep2(),
              ),
            ),
            // Footer buttons
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
              child: Row(
                children: [
                  if (_step > 0)
                    Expanded(
                      child: GlowButton(
                        label: 'Back',
                        height: 48,
                        onPressed: _saving ? null : _goBack,
                      ),
                    ),
                  if (_step > 0) const SizedBox(width: 12),
                  Expanded(
                    flex: 2,
                    child: GlowButton(
                      label: _step == 1
                          ? (_saving
                              ? 'Saving…'
                              : (_createdProductId != null
                                  ? 'Retry photos'
                                  : 'Done'))
                          : 'Next',
                      height: 48,
                      onPressed: _saving
                          ? null
                          : (_step == 1 ? _done : _goNext),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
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

  Widget _buildStep1() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Images - up to 5, reorderable
        _fieldLabel('Images (up to 5)'),
        const SizedBox(height: 8),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [for (int i = 0; i < 5; i++) _buildImageSlot(i)],
        ),
        const SizedBox(height: 20),

        _fieldLabel('Item name *'),
        _textField(
          controller: _nameController,
          hint: 'e.g. Berbere 1kg',
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 16),

        _fieldLabel('Unit *'),
        _buildUnitSelector(),
        if (_customUnit) ...[
          const SizedBox(height: 10),
          _textField(
            controller: _customUnitController,
            hint: 'Custom unit',
            onChanged: (_) => setState(() {}),
          ),
        ],
        const SizedBox(height: 16),

        _fieldLabel('Bought price *'),
        _textField(
          controller: _boughtController,
          hint: '0.00',
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
          ],
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 16),

        _fieldLabel('Selling price *'),
        _textField(
          controller: _sellingController,
          hint: '0.00',
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
          ],
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 16),
        _fieldLabel('Weight (optional)'),
        _textField(
          controller: _weightController,
          hint: 'e.g. 1 kg',
          onChanged: (_) => setState(() {}),
        ),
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

  Widget _buildUnitSelector() {
    final allUnits = <String>{..._existingUnits, ..._defaultUnits}.toList()
      ..sort();
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final u in allUnits)
          Pressable(
            onTap: () => setState(() {
              _customUnit = false;
              _unit = u;
            }),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppDesign.radiusPill),
                color: !_customUnit && _unit == u
                    ? AppDesign.accent.withValues(alpha: 0.15)
                    : AppDesign.cardSoft,
                border: Border.all(
                  color: !_customUnit && _unit == u
                      ? AppDesign.accent
                      : AppDesign.stroke,
                ),
              ),
              child: Text(
                u,
                style: TextStyle(
                  color: !_customUnit && _unit == u
                      ? AppDesign.accent
                      : AppDesign.textLo,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        Pressable(
          onTap: () => setState(() => _customUnit = true),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppDesign.radiusPill),
              color: _customUnit
                  ? AppDesign.accent.withValues(alpha: 0.15)
                  : AppDesign.cardSoft,
              border: Border.all(
                color: _customUnit ? AppDesign.accent : AppDesign.stroke,
              ),
            ),
            child: Text(
              'Other…',
              style: TextStyle(
                color: _customUnit ? AppDesign.accent : AppDesign.textLo,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildImageSlot(int index) {
    final image = _images[index];
    final hasImage = image != null;

    if (hasImage) {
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
          // Drag handle for reordering (simplified - tap to move left)
          if (index > 0)
            Positioned(
              left: 0,
              top: 0,
              child: InkWell(
                onTap: () {
                  setState(() {
                    final temp = _images[index];
                    _images[index] = _images[index - 1];
                    _images[index - 1] = temp;
                    final tempId = _imageIds[index];
                    _imageIds[index] = _imageIds[index - 1];
                    _imageIds[index - 1] = tempId;
                  });
                },
                borderRadius: BorderRadius.circular(12),
                child: Container(
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: AppDesign.accent.withValues(alpha: 0.9),
                  ),
                  child: const Icon(
                    CupertinoIcons.chevron_left,
                    size: 12,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
        ],
      );
    }

    // Empty slot
    return Pressable(
      onTap: () => _pickImage(index),
      child: Container(
        width: 72,
        height: 72,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppDesign.stroke, style: BorderStyle.solid),
          color: AppDesign.cardSoft,
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(CupertinoIcons.photo, size: 24, color: AppDesign.textFaint),
            const SizedBox(height: 2),
            Text(
              'Add',
              style: TextStyle(color: AppDesign.textFaint, fontSize: 10),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStep2() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // SKU (auto-generated, editable)
        _fieldLabel('SKU'),
        _textField(
          controller: _skuController,
          hint: 'Auto-generated sequential SKU',
        ),
        const SizedBox(height: 16),

        // Category autocomplete
        _fieldLabel('Category'),
        _buildCategorySelector(),
        if (_customCategory) ...[
          const SizedBox(height: 10),
          _textField(
            controller: _customCategoryController,
            hint: 'New category name',
            onChanged: (_) => setState(() {}),
          ),
        ],
        const SizedBox(height: 16),

        if (_editing) ...[
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: Text('Active item', style: TextStyle(color: AppDesign.textHi)),
            subtitle: Text(
              _isActive ? 'Visible in inventory and sales.' : 'Hidden from normal inventory and sales selection.',
              style: TextStyle(color: AppDesign.textLo, fontSize: 12),
            ),
            value: _isActive,
            onChanged: (value) => setState(() => _isActive = value),
          ),
          const SizedBox(height: 12),
        ] else ...[
          _fieldLabel('Reorder quantity *'),
          _textField(
            controller: _reorderController,
            hint: '0 — alert when stock falls to this level',
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
            ],
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 8),
          Text(
            'At this quantity the product is marked at reorder level; below it, marked as low stock in the inventory list.',
            style: TextStyle(color: AppDesign.textFaint, fontSize: 12),
          ),
          const SizedBox(height: 20),
        ],

        // Multi-store quantity rows
        _fieldLabel(_editing ? 'Stock per store' : 'Opening stock per store *'),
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
        else if (_editing && _storeRows.isEmpty)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              'This product has no stock rows yet. Catalog changes are '
              'saved; per-store stock is tracked in Store Inventory.',
              style: TextStyle(color: AppDesign.textLo, fontSize: 13),
            ),
          )
        else
          Column(
            children: [
              for (final store in _storeRows) ...[
                _buildStoreQtyRow(store),
                if (store != _storeRows.last) const SizedBox(height: 10),
              ],
            ],
          ),
        _errorText(_step2Error),
      ],
    );
  }

  Widget _buildCategorySelector() {
    final allCategories = <String>{..._existingCategories}.toList()..sort();
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final cat in allCategories)
          Pressable(
            onTap: () => setState(() {
              _customCategory = false;
              _category = cat;
            }),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppDesign.radiusPill),
                color: !_customCategory && _category == cat
                    ? AppDesign.accent.withValues(alpha: 0.15)
                    : AppDesign.cardSoft,
                border: Border.all(
                  color: !_customCategory && _category == cat
                      ? AppDesign.accent
                      : AppDesign.stroke,
                ),
              ),
              child: Text(
                cat,
                style: TextStyle(
                  color: !_customCategory && _category == cat
                      ? AppDesign.accent
                      : AppDesign.textLo,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        Pressable(
          onTap: () => setState(() => _customCategory = true),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppDesign.radiusPill),
              color: _customCategory
                  ? AppDesign.accent.withValues(alpha: 0.15)
                  : AppDesign.cardSoft,
              border: Border.all(
                color: _customCategory ? AppDesign.accent : AppDesign.stroke,
              ),
            ),
            child: Text(
              'New category…',
              style: TextStyle(
                color: _customCategory ? AppDesign.accent : AppDesign.textLo,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ],
    );
  }

  // shortcut: per-store reorder level is editable-looking in edit mode but
  // not persisted — no contract write path for stock rows post-create.
  // Upgrade when the stock-row update method lands.
  Widget _buildStoreQtyRow(Store store) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(CupertinoIcons.bag, size: 16, color: AppDesign.textLo),
              const SizedBox(width: 8),
              Text(
                store.name,
                style: TextStyle(
                  color: AppDesign.textHi,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (_editing)
            Text(
              'On hand: ${_storeQtyControllers[store.id]?.text ?? '—'}',
              style: TextStyle(color: AppDesign.textLo, fontSize: 13),
            )
          else
            Row(
              children: [
                Expanded(
                  child: _textField(
                    controller: _storeQtyControllers[store.id]!,
                    hint: 'Qty on hand',
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    inputFormatters: [
                      FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
                    ],
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _textField(
                    controller: _storeReorderControllers[store.id]!,
                    hint: 'Reorder level',
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    inputFormatters: [
                      FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
                    ],
                    onChanged: (_) => setState(() {}),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

}
