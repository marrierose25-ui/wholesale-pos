import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';

/// Round 3 auth frame (mockup 33): the shared layout of the sign-in and
/// activation screens. Wide (>= 900 px): a green brand panel on the left and
/// the white form card centred on the right, max 400 px wide. Phone: a 140 px
/// brand header on top with the card below.
class AuthFrame extends StatelessWidget {
  final String title;
  final String? shopName;
  final String tagline;
  final Widget child;

  const AuthFrame({
    super.key,
    required this.title,
    required this.child,
    this.shopName,
    this.tagline = 'Selling, stock and loans — in one place.',
  });

  String get _shop {
    final name = (shopName ?? '').trim();
    return name.isEmpty ? 'Wholesale POS' : name;
  }

  Widget _brand({required bool compact}) {
    final shop = _shop;
    final initial = shop.isEmpty ? 'W' : shop.characters.first.toUpperCase();
    return Container(
      color: AppDesign.accent,
      alignment: compact ? Alignment.center : Alignment.centerLeft,
      padding: EdgeInsets.symmetric(horizontal: compact ? 20 : 56),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: compact
            ? CrossAxisAlignment.center
            : CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: compact ? 36 : 48,
                height: compact ? 36 : 48,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.5),
                  ),
                ),
                child: Text(
                  initial,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: compact ? 17 : 22,
                    fontWeight: FontWeight.w800,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Flexible(
                child: Text(
                  shop,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: compact ? 19 : 30,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.5,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
            ],
          ),
          if (!compact) ...[
            const SizedBox(height: 16),
            Text(
              tagline,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.92),
                fontSize: 15,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _card() {
    return KitCard(
      padding: const EdgeInsets.all(26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            title,
            style: TextStyle(
              color: AppDesign.textStrong,
              fontSize: 21,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.3,
              fontFamily: AppDesign.fontBody,
            ),
          ),
          const SizedBox(height: 18),
          child,
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 900;
          if (wide) {
            return Row(
              children: [
                Expanded(
                  child: SafeArea(
                    right: false,
                    child: SizedBox.expand(child: _brand(compact: false)),
                  ),
                ),
                Expanded(
                  child: SafeArea(
                    left: false,
                    child: Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(24),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 400),
                          child: _card(),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
          }
          return SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(height: 140, child: _brand(compact: true)),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 400),
                        child: _card(),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
