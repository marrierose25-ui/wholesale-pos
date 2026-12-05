import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import 'purchasing_common.dart';

/// Direct Purchase — step 2: Select Store.
///
/// Lists the real stores supplied by the parent (loaded through
/// InventoryRepository — this screen never queries anything itself). The
/// cashier picks exactly one receiving store; the Next button stays
/// disabled until a selection exists, and the chosen [Store] is returned
/// to the flow via [Navigator.pop].
class SelectStoreScreen extends StatefulWidget {
  /// Stores already loaded by the composition layer.
  final List<Store> stores;

  /// Pre-selected store when the cashier navigated back from a later step.
  final Store? selected;

  const SelectStoreScreen({
    super.key,
    required this.stores,
    this.selected,
  });

  @override
  State<SelectStoreScreen> createState() => _SelectStoreScreenState();
}

class _SelectStoreScreenState extends State<SelectStoreScreen> {
  Store? _selected;

  @override
  void initState() {
    super.initState();
    _selected = widget.selected;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _header(),
            const SizedBox(height: 16),
            Expanded(child: _body()),
            if (_selected != null) _nextBar(),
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
              'Select Store',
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
    if (widget.stores.isEmpty) {
      return const PurchasingEmptyState(
        icon: CupertinoIcons.house,
        title: 'No stores yet',
        subtitle: 'Add a store before recording a direct purchase.',
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
      itemCount: widget.stores.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, i) {
        final store = widget.stores[i];
        final selected = _selected?.id == store.id;
        return PurchasingCard(
          onTap: () => setState(() => _selected = store),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      store.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      selected ? 'Receiving store — selected' : 'Receiving store',
                      style: TextStyle(
                        color: selected ? AppDesign.accent : AppDesign.textLo,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                selected
                    ? CupertinoIcons.checkmark_circle_fill
                    : CupertinoIcons.circle,
                size: 20,
                color: selected ? AppDesign.accent : AppDesign.textFaint,
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _nextBar() {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
        child: SizedBox(
          width: double.infinity,
          height: 46,
          child: FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppDesign.accent,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
              ),
            ),
            onPressed: () => Navigator.of(context).pop(_selected),
            child: const Text(
              'Next',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
        ),
      ),
    );
  }
}
