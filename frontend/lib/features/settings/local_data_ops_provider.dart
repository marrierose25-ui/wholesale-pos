import 'package:pos_contracts/pos_contracts.dart' show LocalDataOps;

/// Provider for LocalDataOps operations on native platform.
abstract class LocalDataOpsProvider {
  LocalDataOps get localDataOps;
}
