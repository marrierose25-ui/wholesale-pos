import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../api/cloud_api_client.dart';

/// Web/PWA [ShopProfileRepository] over the pos-api shop profile actions.
class CloudShopProfileRepository implements ShopProfileRepository {
  final CloudApiClient _api;

  CloudShopProfileRepository(this._api);

  @override
  Future<ShopProfile?> get() async {
    final json = await _api.call('get_shop_profile', const {});
    final row = json['shop_profile'];
    if (row is! Map) return null;
    return ShopProfile.fromMap(Map<String, dynamic>.from(row));
  }

  @override
  Future<void> save(ShopProfile profile, {required String userId}) async {
    await _api.call('save_shop_profile', {
      'shop_profile': {
        'id': 'shop',
        'name': profile.name,
        'phone': profile.phone,
        'address': profile.address,
        'tin': profile.tin,
        'footer_note': profile.footerNote,
        'logo_base64': profile.logoBase64,
        'banks': profile.banks.join('\n'),
      },
    });
  }
}
