/// Owner-authorized control for whether a store may directly deduct POS stock.
abstract interface class StorePosConfigurationRepository {
  Future<void> setStorePosDirectDeductionAsOwner(
    String id,
    bool enabled, {
    required String userId,
  });
}
