import 'package:pos_core/pos_core.dart';

/// Owner-set shop details printed on every document. Every field is optional.
abstract class ShopProfileRepository {
  /// The saved profile, or null when the owner has not set one yet.
  Future<ShopProfile?> get();

  /// Saves the profile. Owner only: the native engine and the server both
  /// refuse a non-owner.
  Future<void> save(ShopProfile profile, {required String userId});
}
