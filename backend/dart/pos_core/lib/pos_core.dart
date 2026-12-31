/// Wholesale POS domain entities.
///
/// Pure Dart: this package intentionally has no Flutter, SQLite, Supabase, or
/// presentation imports so every layer (native repositories, cloud clients,
/// sync, UI) can share one authoritative model definition.
library;

export 'src/modules/bulk_orders/domain/bulk_order_math.dart';
export 'src/modules/bulk_orders/domain/entities/bulk_order.dart';
export 'credit.dart';
export 'reporting.dart';
export 'src/shared/cost_math.dart';
export 'src/modules/catalog/domain/entities/product.dart';
export 'src/modules/catalog/domain/entities/product_pack_unit.dart';
export 'src/modules/inventory/domain/contracts/pos_inventory_repository.dart';
export 'src/modules/inventory/domain/entities/inventory_item.dart';
export 'src/modules/inventory/domain/entities/store.dart';
export 'src/modules/inventory/domain/entities/store_inventory.dart';
export 'src/modules/register/domain/entities/cash_movement.dart';
export 'src/modules/register/domain/entities/register_day.dart';
export 'src/modules/register/domain/entities/shift.dart';
export 'src/modules/register/domain/entities/workers_pay_entry.dart';
export 'src/modules/salesman/salesman.dart';
export 'src/modules/shop/domain/entities/shop_profile.dart';
export 'src/modules/sales/domain/collect_later_math.dart';
export 'src/modules/sales/domain/refund_way.dart';
export 'src/modules/sales/domain/sale_edit_math.dart';
export 'src/modules/sales/domain/giveaway_math.dart';
export 'src/modules/sales/domain/entities/sale.dart';
export 'src/modules/sales/domain/entities/sale_item.dart';
export 'src/modules/sales/domain/entities/sale_payment.dart';
export 'src/modules/sales/domain/entities/sale_pickup.dart';
export 'src/modules/sales/domain/entities/sale_revision.dart';
export 'src/modules/sales/domain/entities/void_request.dart';
export 'src/modules/users/domain/entities/user.dart';
export 'src/modules/users/domain/rights.dart';
export 'src/modules/warehouse/domain/entities/picklist.dart';
export 'src/modules/warehouse/domain/entities/picklist_customer.dart';
export 'src/modules/warehouse/domain/entities/picklist_item.dart';
export 'src/modules/warehouse/domain/warehouse_quantity.dart';
