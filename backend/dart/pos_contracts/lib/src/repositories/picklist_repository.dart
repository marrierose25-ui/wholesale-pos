import 'package:pos_core/warehouse.dart';

abstract class PicklistRepository {
  /// All picklists, newest first. When [status] is provided (PENDING /
  /// PARTIAL / COMPLETED) the list is narrowed to that state.
  Future<List<Picklist>> getPicklists({String? status});

  /// The line items of one picklist.
  Future<List<PicklistItem>> getItems(String picklistId);

  /// Creates a picklist header together with its items, atomically.
  Future<void> createPicklist(Picklist picklist, List<PicklistItem> items);

  /// Saves how much of each line is given and re-derives the header status.
  /// What a list asks for belongs to its sale: edit the sale to change it.
  /// [userId] is who gives; the server knows it from the session.
  Future<void> updateItemQuantities(
    String picklistId,
    List<PicklistItem> updatedItems, {
    String? userId,
  });

  /// The saved customer directory (schema 21), newest-typed names first.
  Future<List<PicklistCustomer>> getCustomers();

  /// Persists a new directory entry. Throws when the name is blank.
  Future<void> addCustomer(PicklistCustomer customer);

  /// Soft-deletes one line. When it was the last active line the header is
  /// soft-deleted too, so the list leaves the queue instead of becoming empty.
  Future<void> deletePicklistItem(String picklistId, String itemId);

  /// Soft-deletes a whole list (header + lines) so every device hides it.
  Future<void> deletePicklist(String picklistId);

  /// Undoes a given quantity of one line (owner only).
  Future<void> undoGive(
    String picklistId,
    String itemId,
    int quantity, {
    required String userId,
  });
}
