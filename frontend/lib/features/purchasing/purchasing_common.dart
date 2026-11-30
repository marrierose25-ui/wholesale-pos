import 'package:material_ui/material_ui.dart';

import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import '../../core/utils/date_formatter.dart';

/// Everything the purchasing screens need, loaded once by
/// [PurchasingScreen]: the three procurement lists plus the store and
/// product catalogues used to resolve names and feed pickers.
class PurchasingData {
  final List<Supplier> suppliers;
  final List<PurchaseOrder> orders;
  final List<PurchaseReceipt> receipts;
  final List<Store> stores;
  final List<Product> products;

  const PurchasingData({
    required this.suppliers,
    required this.orders,
    required this.receipts,
    required this.stores,
    required this.products,
  });
}

String supplierName(PurchasingData data, String id) {
  for (final s in data.suppliers) {
    if (s.id == id) return s.name;
  }
  return 'Unknown supplier';
}

String storeName(PurchasingData data, String id) {
  for (final s in data.stores) {
    if (s.id == id) return s.name;
  }
  return 'Unknown store';
}

String productName(PurchasingData data, String id) {
  for (final p in data.products) {
    if (p.id == id) return p.name;
  }
  return 'Unknown product';
}

String productUnit(PurchasingData data, String id) {
  for (final p in data.products) {
    if (p.id == id) return p.unit;
  }
  return '';
}

PurchaseOrder? orderById(PurchasingData data, String id) {
  for (final o in data.orders) {
    if (o.id == id) return o;
  }
  return null;
}

String purchaseOrderStatusLabel(PurchaseOrderStatus status) =>
    switch (status) {
      PurchaseOrderStatus.draft => 'Draft',
      PurchaseOrderStatus.ordered => 'Ordered',
      PurchaseOrderStatus.partiallyReceived => 'Partially received',
      PurchaseOrderStatus.fullyReceived => 'Fully received',
      PurchaseOrderStatus.cancelled => 'Cancelled',
    };

Color purchaseOrderStatusColor(PurchaseOrderStatus status) => switch (status) {
      PurchaseOrderStatus.draft => AppDesign.textLo,
      PurchaseOrderStatus.ordered => AppDesign.accent,
      PurchaseOrderStatus.partiallyReceived => AppDesign.warning,
      PurchaseOrderStatus.fullyReceived => AppDesign.success,
      PurchaseOrderStatus.cancelled => AppDesign.danger,
    };

/// Short human label for an order in lists: supplier + created date.
String orderTitle(PurchasingData data, PurchaseOrder order) =>
    '${supplierName(data, order.supplierId)} · '
    '${formatAddisDate(order.createdAt)}';

/// Shared field label used across the purchasing forms.
class PurchasingFieldLabel extends StatelessWidget {
  final String text;
  const PurchasingFieldLabel(this.text, {super.key});

  @override
  Widget build(BuildContext context) => Padding(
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
}

InputDecoration purchasingInputDecoration(String hint) => InputDecoration(
      hintText: hint,
      hintStyle: TextStyle(color: AppDesign.textLo.withValues(alpha: 0.5)),
      filled: true,
      fillColor: AppDesign.cardSoft,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        borderSide: BorderSide(color: AppDesign.stroke),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        borderSide: BorderSide(color: AppDesign.stroke),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        borderSide: BorderSide(color: AppDesign.accent),
      ),
    );

/// Status pill shared by the order list, detail header and receipts.
class PurchasingStatusChip extends StatelessWidget {
  final PurchaseOrderStatus status;
  const PurchasingStatusChip(this.status, {super.key});

  @override
  Widget build(BuildContext context) {
    final color = purchaseOrderStatusColor(status);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppDesign.radiusPill),
        color: color.withValues(alpha: 0.12),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Text(
        purchaseOrderStatusLabel(status),
        style: TextStyle(
          color: color,
          fontSize: 11,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

/// Card container matching the inventory list rows.
class PurchasingCard extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  const PurchasingCard({super.key, required this.child, this.onTap});

  @override
  Widget build(BuildContext context) {
    final card = Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
        boxShadow: AppDesign.cardShadow(),
      ),
      child: child,
    );
    if (onTap == null) return card;
    return Pressable(onTap: onTap, child: card);
  }
}

/// Filter chip row item, same visual language as the inventory store chips.
class PurchasingFilterChip extends StatelessWidget {
  final bool selected;
  final String label;
  final VoidCallback onTap;
  const PurchasingFilterChip({
    super.key,
    required this.selected,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) => Pressable(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppDesign.radiusPill),
            color: selected
                ? AppDesign.accent.withValues(alpha: 0.15)
                : AppDesign.cardSoft,
            border: Border.all(
              color: selected ? AppDesign.accent : AppDesign.stroke,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? AppDesign.accent : AppDesign.textLo,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      );
}

/// Centered empty-state block used by every purchasing list.
class PurchasingEmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  const PurchasingEmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconChip(icon: icon, size: 56),
              const SizedBox(height: 12),
              Text(
                title,
                style: TextStyle(
                  color: AppDesign.textHi,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: TextStyle(color: AppDesign.textLo, fontSize: 13),
              ),
            ],
          ),
        ),
      );
}
