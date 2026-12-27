import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../app_design.dart';

/// 44 px search field with a leading magnifier icon.
class SearchBox extends StatelessWidget {
  final TextEditingController? controller;
  final String hint;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onClear;

  const SearchBox({
    super.key,
    this.controller,
    this.hint = 'Search',
    this.onChanged,
    this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
        border: Border.all(color: AppDesign.fieldBorder),
        boxShadow: AppDesign.pillShadow,
      ),
      child: Row(
        children: [
          Icon(CupertinoIcons.search, size: 17, color: AppDesign.textMuted),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: controller,
              onChanged: onChanged,
              style: TextStyle(
                color: AppDesign.textStrong,
                fontSize: 13.5,
                fontFamily: AppDesign.fontBody,
              ),
              decoration: InputDecoration(
                visualDensity: VisualDensity.standard,
                hintText: hint,
                hintStyle: TextStyle(
                  color: AppDesign.textMuted,
                  fontSize: 13.5,
                  fontFamily: AppDesign.fontBody,
                ),
                isDense: true,
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                contentPadding: const EdgeInsets.symmetric(vertical: 12),
              ),
            ),
          ),
          if (onClear != null &&
              controller != null &&
              controller!.text.isNotEmpty)
            GestureDetector(
              onTap: onClear,
              child: Icon(
                CupertinoIcons.clear_circled_solid,
                size: 17,
                color: AppDesign.textMuted,
              ),
            ),
        ],
      ),
    );
  }
}
