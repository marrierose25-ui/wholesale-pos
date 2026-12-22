import 'package:material_ui/material_ui.dart';

/// Round 4 J3: a tab screen whose state can be asked to reload its data when
/// the user selects (or re-selects) its nav entry.
mixin RefreshableTab<T extends StatefulWidget> on State<T> {
  void refreshTab();
}
