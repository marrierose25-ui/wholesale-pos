import 'package:flutter/widgets.dart';

/// Settings sections that only a phone or PC has. The web has none.
class SettingsExtras {
  final Widget? sync;
  final List<Widget> dataTiles;
  final Future<SettingsBoot> Function()? boot;

  const SettingsExtras({
    this.sync,
    this.dataTiles = const <Widget>[],
    this.boot,
  });
}

/// One round-trip settings bootstrap result (stay-signed-in + pending count).
class SettingsBoot {
  final String? remember;
  final int pendingOwnerActions;
  final bool pendingOwnerActionsCorrupt;

  const SettingsBoot({
    this.remember,
    this.pendingOwnerActions = 0,
    this.pendingOwnerActionsCorrupt = false,
  });
}
