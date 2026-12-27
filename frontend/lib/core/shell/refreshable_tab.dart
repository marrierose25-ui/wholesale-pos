import 'package:material_ui/material_ui.dart';

/// A tab screen whose state can be asked to reload its data when
/// the user selects (or re-selects) its nav entry.
mixin RefreshableTab<T extends StatefulWidget> on State<T> {
  void refreshTab();
}
