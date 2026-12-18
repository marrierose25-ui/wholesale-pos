import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import 'history/sale_history_source.dart';
import 'history/sale_preview_screen.dart';

/// Opens the sale preview (Round 3, C4). Kept as a thin wrapper so every
/// older caller keeps working: it pushes [SalePreviewScreen] instead of the
/// old dialog. [onChanged] fires after an edit, return or void.
Future<void> showSaleDetails({
  required BuildContext context,
  required Sale sale,
  required SaleRepository repository,
  required User currentUser,
  PickupRepository? pickups,
  CreditRepository? creditRepository,
  PosInventoryRepository? inventoryRepository,
  VoidCallback? onChanged,
}) {
  return openSalePreview(
    context,
    sale: sale,
    deps: SaleScreensDeps(
      sales: repository,
      currentUser: currentUser,
      pickups: pickups,
      credit: creditRepository,
      inventory: inventoryRepository,
      onChanged: onChanged,
    ),
  );
}
