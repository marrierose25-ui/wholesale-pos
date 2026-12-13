/// Owner-authorized control for whether a store may directly deduct POS stock
/// and whether it auto-generates warehouse picklists.
abstract interface class StorePosConfigurationRepository {
  Future<void> setStorePosDirectDeductionAsOwner(
    String id,
    bool enabled, {
    required String userId,
  });

  Future<void> setStoreAutoPicklistAsOwner(
    String id,
    bool enabled, {
    required String userId,
  });
}
