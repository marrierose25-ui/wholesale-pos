import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/physics.dart';
import 'package:pos_contracts/pos_contracts.dart';
import '../utils/date_formatter.dart';

/// Inventory-look design system — theme-aware.
///
/// A single source of truth for the look the owner asked for: the compact
/// Inventory/Purchased screens' visual language (Outfit type, navy ink,
/// pale blue-grey surfaces, green actions, blue selection) applied to the
/// whole app. The surface and text tokens flip between the light palette
/// and a derived dark palette, while the green/blue semantics stay
/// constant because they read well on both. Screens compose these tokens
/// and the shared widgets below instead of hard-coding colours.
///
/// The active palette is chosen once per frame from the app's theme mode via
/// [AppDesign.setMode]; every `AppDesign.xxx` colour getter then resolves to
/// the right value for the current brightness. Call [setMode] from the root
/// build before returning [MaterialApp] so children read the updated tokens.
class AppDesign {
  AppDesign._();

  // ---- Active palette selection ----------------------------------------
  static AppPalette _p = _darkPalette;
  static bool get isDark => _p.brightness == Brightness.dark;

  /// Point every `AppDesign` colour getter at the palette for [brightness].
  static void setMode(Brightness brightness) =>
      _p = brightness == Brightness.light ? _lightPalette : _darkPalette;

  /// Rebuilds everything under [context]. The colours are not inherited, so
  /// after a switch of light and dark a const widget kept its old ones.
  static void rebuildAll(BuildContext context) {
    void visit(Element element) {
      element.markNeedsBuild();
      element.visitChildren(visit);
    }

    (context as Element).visitChildren(visit);
  }

  // ---- Theme-aware surfaces + text -------------------------------------
  static Color get bg => _p.bg;
  static Color get bgElevated => _p.bgElevated;
  static Color get card => _p.card;
  static Color get cardSoft => _p.cardSoft;
  static Color get stroke => _p.stroke;
  static Color get strokeStrong => _p.strokeStrong;
  static Color get textHi => _p.textHi;
  static Color get textLo => _p.textLo;
  static Color get textFaint => _p.textFaint;
  static Color get textOnPale => _p.textOnPale;

  // ---- Inventory-look surfaces ------------------------------------------
  // Pale blue-grey fills from the Inventory/Purchased screens. Each has a
  // dark counterpart in the palette so nothing renders light-only.
  static Color get appBar => _p.appBar;
  static Color get panel => _p.panel;
  static Color get purchaseCard => _p.purchaseCard;
  static Color get purchaseCardHeader => _p.purchaseCardHeader;
  static Color get purchaseCardEdge => _p.purchaseCardEdge;
  static Color get paleLine => _p.paleLine;
  static Color get tabTrack => _p.tabTrack;
  static Color get tileFill => _p.tileFill;
  static Color get chipFill => _p.chipFill;
  static Color get chipEdge => _p.chipEdge;
  static Color get chipText => _p.chipText;
  static Color get selectedFill => _p.selectedFill;

  // ---- tokens (shared UI kit look) -----------------------------
  static Color get screenBg => _p.screenBg;
  static Color get cardBorder => _p.cardBorder;
  static Color get fieldBorder => _p.fieldBorder;
  static Color get fieldFill => _p.fieldFill;
  static Color get hairline => _p.hairline;
  static Color get headerTint => _p.headerTint;
  static Color get textStrong => _p.textStrong;
  static Color get textMuted => _p.textMuted;
  static Color get textSecondary => _p.textSecondary;

  // Status chip pairs (fill / text).
  static Color get chipGreenFill => _p.chipGreenFill;
  static Color get chipGreenText => _p.chipGreenText;
  static Color get chipBlueFill => _p.chipBlueFill;
  static Color get chipBlueText => _p.chipBlueText;
  static Color get chipAmberFill => _p.chipAmberFill;
  static Color get chipAmberText => _p.chipAmberText;
  static Color get chipRedFill => _p.chipRedFill;
  static Color get chipRedText => _p.chipRedText;
  static Color get chipGreyFill => _p.chipGreyFill;
  static Color get chipGreyText => _p.chipGreyText;
  static Color get chipPurpleFill => _p.chipPurpleFill;
  static Color get chipPurpleText => _p.chipPurpleText;

  // Money tones.
  static Color get amountGreen => _p.amountGreen;
  static Color get amountAmber => _p.amountAmber;
  static Color get amountRed => _p.amountRed;

  // ---- Brand accent + semantic colours ---------------------------------
  // Primary action green (FAB, Finish/Next, totals, add-actions) — the
  // inventory look's action colour, per owner decision D1.
  static const Color primary = Color(0xFF1E9E5A);
  static const Color onPrimary = Colors.white;

  /// The floating bar at the bottom of a phone; white on it reads in light
  /// and dark.
  static const Color phoneBar = Color(0xFF14532D);

  // Price/money green — list prices and price accents.
  static const Color price = Color(0xFF3DB46D);

  // Active/selection blue — segmented tabs, selected states, arrows.
  static const Color blue = Color(0xFF1F6FD0);
  // Brighter tint for icons/active labels on near-black surfaces.
  static const Color blueBright = Color(0xFF4C8DFF);
  static const Color blueDeep = Color(0xFF1A56A8);
  static const Color onBlue = Colors.white;

  /// Link/SKU blue — slightly deeper than [blue] on light surfaces.
  static Color get link =>
      isDark ? const Color(0xFF6E9BF5) : const Color(0xFF2B6CB8);

  /// The strip on top of each history entry on a phone.
  static Color get historyStrip =>
      Color.alphaBlend(accent.withValues(alpha: isDark ? 0.36 : 0.24), card);

  /// The accent to use for icons/labels sitting ON a surface.
  static Color get accent => isDark ? blueBright : blue;

  /// Neutral rounded fill behind a selected sidebar row — never a solid
  /// accent block.
  static Color get tertiaryFill =>
      isDark ? const Color(0x3D6B7280) : const Color(0x1F6B7280);

  // Linear/Vercel semantic palette: emerald-600 / red-600 / amber-600.
  static const Color success = Color(0xFF059669);
  static const Color danger = Color(0xFFDC2626);
  static const Color warning = Color(0xFFD97706);

  /// Solid accent — flat fill, no gradient.
  static const LinearGradient buttonGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [primary, primary],
  );

  // ---- Radii / spacing --------------------------------------------------
  static const double radiusCard = 13;
  static const double radiusCardSm = 8;
  static const double radiusPill = 999;
  static const double radiusButton = 100;

  // metrics.
  static const double cardRadius = 14;
  static const double fieldHeight = 46;
  static const double fieldRadius = 12;
  static const double pillHeight = 38;
  static const double pillRadius = 19;
  static const double roundIconButtonSize = 40;

  /// card elevation: `0 1 3 rgba(16,24,40,.06)`.
  static List<BoxShadow> get softCardShadow => [
    BoxShadow(
      color: const Color(0xFF101828).withValues(alpha: isDark ? 0.30 : 0.06),
      blurRadius: 3,
      offset: const Offset(0, 1),
    ),
  ];

  /// Soft elevation used by pills and round icon buttons.
  static List<BoxShadow> get pillShadow => [
    BoxShadow(
      color: const Color(0xFF101828).withValues(alpha: isDark ? 0.30 : 0.08),
      blurRadius: 4,
      offset: const Offset(0, 1),
    ),
  ];

  /// iOS inset-grouped list corner radius (~10pt continuous).
  static const double radiusGrouped = 10;

  // ---- Signature background gradient (theme-aware) ---------------------
  static List<Color> get auroraColors => _p.aurora;

  /// A soft NEUTRAL shadow. Colored glows are a Material/fintech artifact —
  /// elevation is conveyed with black only.
  static BoxShadow blueGlow({double alpha = 0.30, double blur = 22}) {
    return BoxShadow(
      color: Colors.black.withValues(alpha: isDark ? 0.30 : 0.04),
      blurRadius: 18,
      offset: const Offset(0, 6),
    );
  }

  /// Tight, soft card elevation — one contact shadow and a faint ambient
  /// lift. Direction B uses subtle 2+6px shadows with lower alpha.
  static List<BoxShadow> cardShadow({bool? dark}) {
    final isDark = dark ?? AppDesign.isDark;
    return [
      BoxShadow(
        color: Colors.black.withValues(alpha: isDark ? 0.28 : 0.05),
        blurRadius: 2,
        offset: const Offset(0, 1),
      ),
      BoxShadow(
        color: Colors.black.withValues(alpha: isDark ? 0.30 : 0.06),
        blurRadius: 6,
        offset: const Offset(0, 4),
      ),
    ];
  }

  /// The card fill: a solid iOS surface (systemBackground /
  /// secondarySystemBackground), not a gradient.
  static LinearGradient get glassFill => LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [_p.card, _p.card],
  );

  // ---- Direction B typography -------------------------------------------
  // Outfit for everything — body and data/money alike (owner decision:
  // the previous families are removed entirely). The family ships as TTF assets
  // declared in pubspec.yaml, so it resolves offline on every platform
  // (Windows, Android, web) with no runtime fetch and no google_fonts
  // dependency. If the assets ever go missing the engine falls back to the
  // platform stack, which is why the app must never depend on this for
  // legibility. Ethiopic glyphs are not in Outfit: see [fontFallback].
  static const String fontBody = 'Outfit';
  static const String fontData = 'Outfit';

  /// Outfit has no Ethiopic letters; Amharic text falls back to this one.
  static const List<String> fontFallback = ['NotoSansEthiopic'];

  /// Body text style. Respects the active brightness for colour.
  static TextStyle body({Color? color, double? fontSize, FontWeight? weight}) =>
      TextStyle(
        color: color ?? textHi,
        fontSize: fontSize ?? 17,
        fontWeight: weight ?? FontWeight.w400,
        fontFamily: fontBody,
        height: 1.35,
      );

  /// Monospace data/monetary style. Tabular figures so money columns align.
  static TextStyle data({Color? color, double? fontSize, FontWeight? weight}) =>
      TextStyle(
        color: color ?? textHi,
        fontFamily: fontData,
        fontSize: fontSize ?? 14,
        fontWeight: weight ?? FontWeight.w500,
        fontFeatures: const [FontFeature.tabularFigures()],
      );

  // ---- Inventory-look type scale -----------------------------------------
  // Named styles mirroring the Inventory/Purchased screens so screens stop
  // hand-rolling sizes. All are getters (not const) so colours follow
  // setMode; fontFamily is the const [fontBody].

  /// Top-level tab header: 22/w700, tight tracking.
  static TextStyle get typePageTitle => TextStyle(
    color: textHi,
    fontSize: 22,
    fontWeight: FontWeight.w700,
    letterSpacing: -0.4,
    fontFamily: fontBody,
    height: 1.15,
  );

  /// Header subtitle under [typePageTitle]: 13, secondary colour.
  static TextStyle get typePageSubtitle =>
      TextStyle(color: textLo, fontSize: 13, fontFamily: fontBody);

  /// Pushed child-screen app bar title: 16.5/w600, centred.
  static TextStyle get typeBarTitle => TextStyle(
    color: textHi,
    fontSize: 16.5,
    fontWeight: FontWeight.w600,
    fontFamily: fontBody,
  );

  /// List row primary text (item/product name): 13/w700.
  static TextStyle get typeItemTitle => TextStyle(
    color: textHi,
    fontSize: 13,
    fontWeight: FontWeight.w700,
    fontFamily: fontBody,
  );

  /// List row secondary text (qty + unit): 11.5/w500.
  static TextStyle get typeItemMeta => TextStyle(
    color: textLo,
    fontSize: 11.5,
    fontWeight: FontWeight.w500,
    fontFamily: fontBody,
  );

  /// SKU / code / link text: 11/w500 in [link] blue.
  static TextStyle get typeCode => TextStyle(
    color: link,
    fontSize: 11,
    fontWeight: FontWeight.w500,
    fontFamily: fontBody,
  );

  /// Money/price text: 13/w600 in [price] green.
  static TextStyle get typePrice => TextStyle(
    color: price,
    fontSize: 13,
    fontWeight: FontWeight.w600,
    fontFamily: fontBody,
  );

  /// Card/section heading: 13/w600.
  static TextStyle get typeSectionTitle => TextStyle(
    color: textHi,
    fontSize: 13,
    fontWeight: FontWeight.w600,
    fontFamily: fontBody,
  );

  /// Table header cell: 11/w600.
  static TextStyle get typeTableHead => TextStyle(
    color: textHi,
    fontSize: 11,
    fontWeight: FontWeight.w600,
    fontFamily: fontBody,
  );

  /// Table body cell: 11 regular.
  static TextStyle get typeTableCell =>
      TextStyle(color: textHi, fontSize: 11, fontFamily: fontBody);

  /// Small caption/label: 11, secondary colour.
  static TextStyle get typeCaption =>
      TextStyle(color: textLo, fontSize: 11, fontFamily: fontBody);

  /// Form field label: 12/w600, secondary colour.
  static TextStyle get typeFieldLabel => TextStyle(
    color: textLo,
    fontSize: 12,
    fontWeight: FontWeight.w600,
    fontFamily: fontBody,
  );
}

/// A brightness-scoped set of surface/text colours. Two const instances
/// ([_darkPalette] / [_lightPalette]) are selected at runtime by [AppDesign].
class AppPalette {
  final Brightness brightness;
  final Color bg;
  final Color bgElevated;
  final Color card;
  final Color cardSoft;
  final Color stroke;
  final Color strokeStrong;
  final Color textHi;
  final Color textLo;
  final Color textFaint;
  final Color textOnPale;
  final Color appBar;
  final Color panel;
  final Color purchaseCard;
  final Color purchaseCardHeader;
  final Color purchaseCardEdge;
  final Color paleLine;
  final Color tabTrack;
  final Color tileFill;
  final Color chipFill;
  final Color chipEdge;
  final Color chipText;
  final Color selectedFill;
  final Color screenBg;
  final Color cardBorder;
  final Color fieldBorder;
  final Color fieldFill;
  final Color hairline;
  final Color headerTint;
  final Color textStrong;
  final Color textMuted;
  final Color textSecondary;
  final Color chipGreenFill;
  final Color chipGreenText;
  final Color chipBlueFill;
  final Color chipBlueText;
  final Color chipAmberFill;
  final Color chipAmberText;
  final Color chipRedFill;
  final Color chipRedText;
  final Color chipGreyFill;
  final Color chipGreyText;
  final Color chipPurpleFill;
  final Color chipPurpleText;
  final Color amountGreen;
  final Color amountAmber;
  final Color amountRed;
  final List<Color> aurora;

  const AppPalette({
    required this.brightness,
    required this.bg,
    required this.bgElevated,
    required this.card,
    required this.cardSoft,
    required this.stroke,
    required this.strokeStrong,
    required this.textHi,
    required this.textLo,
    required this.textFaint,
    required this.textOnPale,
    required this.appBar,
    required this.panel,
    required this.purchaseCard,
    required this.purchaseCardHeader,
    required this.purchaseCardEdge,
    required this.paleLine,
    required this.tabTrack,
    required this.tileFill,
    required this.chipFill,
    required this.chipEdge,
    required this.chipText,
    required this.selectedFill,
    required this.screenBg,
    required this.cardBorder,
    required this.fieldBorder,
    required this.fieldFill,
    required this.hairline,
    required this.headerTint,
    required this.textStrong,
    required this.textMuted,
    required this.textSecondary,
    required this.chipGreenFill,
    required this.chipGreenText,
    required this.chipBlueFill,
    required this.chipBlueText,
    required this.chipAmberFill,
    required this.chipAmberText,
    required this.chipRedFill,
    required this.chipRedText,
    required this.chipGreyFill,
    required this.chipGreyText,
    required this.chipPurpleFill,
    required this.chipPurpleText,
    required this.amountGreen,
    required this.amountAmber,
    required this.amountRed,
    required this.aurora,
  });
}

/// iOS system colours: pure black grouped background in dark mode,
/// systemGroupedBackground (#F2F2F7) in light mode.
const AppPalette _darkPalette = AppPalette(
  brightness: Brightness.dark,
  bg: Color(0xFF000000),
  bgElevated: Color(0xFF1C1C1E),
  card: Color(0xFF1C1C1E),
  cardSoft: Color(0xFF2C2C2E),
  stroke: Color(0x1FFFFFFF), // white @ ~12%
  strokeStrong: Color(0x29FFFFFF), // white @ ~16%
  textHi: Color(0xFFFFFFFF),
  textLo: Color(0x99EBEBF5), // label secondary
  textFaint: Color(0x4DFFFFFF), // label tertiary
  textOnPale: Color(0xFF9DB4CE), // secondary text on pale surfaces
  appBar: Color(0xFF1A2230),
  panel: Color(0xFF26334A),
  purchaseCard: Color(0xFF232F42),
  purchaseCardHeader: Color(0xFF2C3B52),
  purchaseCardEdge: Color(0xFF33415C),
  paleLine: Color(0xFF3A4A63),
  tabTrack: Color(0x14FFFFFF), // white @ ~8%
  tileFill: Color(0xFF3A4A63),
  chipFill: Color(0xFF1E4630),
  chipEdge: Color(0xFF2E6B47),
  chipText: Color(0xFF5BD694),
  selectedFill: Color(0xFF1E3A2C),
  screenBg: Color(0xFF000000),
  cardBorder: Color(0x1FFFFFFF),
  fieldBorder: Color(0x29FFFFFF),
  fieldFill: Color(0xFF1C1C1E),
  hairline: Color(0x14FFFFFF),
  headerTint: Color(0xFF1A2230),
  textStrong: Color(0xFFFFFFFF),
  textMuted: Color(0x99EBEBF5),
  textSecondary: Color(0xFFB4BCC8),
  chipGreenFill: Color(0xFF1E4630),
  chipGreenText: Color(0xFF5BD694),
  chipBlueFill: Color(0xFF1E3A5F),
  chipBlueText: Color(0xFF8AB8FF),
  chipAmberFill: Color(0xFF4A3410),
  chipAmberText: Color(0xFFF5C26B),
  chipRedFill: Color(0xFF4A1F1C),
  chipRedText: Color(0xFFF97066),
  chipGreyFill: Color(0xFF2C2C2E),
  chipGreyText: Color(0xFFD0D5DD),
  chipPurpleFill: Color(0xFF33265E),
  chipPurpleText: Color(0xFFB692F6),
  amountGreen: Color(0xFF1E9E5A),
  amountAmber: Color(0xFFF79009),
  amountRed: Color(0xFFF04438),
  aurora: [Color(0xFF000000), Color(0xFF000000), Color(0xFF000000)],
);

const AppPalette _lightPalette = AppPalette(
  brightness: Brightness.light,
  bg: Color(0xFFF4F6F8), // the same as screenBg: one page, one colour
  bgElevated: Color(0xFFFFFFFF),
  card: Color(0xFFFFFFFF),
  cardSoft: Color(0xFFF3F4F6),
  stroke: Color(0x14E5E7EB), // #E5E7EB @ ~8% — hairline card border
  strokeStrong: Color(0x26E5E7EB), // #E5E7EB @ ~15%
  textHi: Color(0xFF1B2B4B), // inventory navy — primary text
  textLo: Color(0xFF6B7280), // gray-500
  textFaint: Color(0xFF9CA3AF), // gray-400
  textOnPale: Color(0xFF5A6B8C), // secondary text on pale-blue surfaces
  appBar: Color(0xFFF1F0F5), // lavender app bar from the reference
  panel: Color(0xFFE3ECF7), // pale blue info surface
  purchaseCard: Color(0xFFE9EEF6),
  purchaseCardHeader: Color(0xFFD9E4F2),
  purchaseCardEdge: Color(0xFFD4DEEC),
  paleLine: Color(0xFFB9C6DA),
  tabTrack: Color(0xFFE8E8F0), // segmented pill track
  tileFill: Color(0xFFC7D4E6), // letter tile
  chipFill: Color(0xFFD9F2E4), // mint filter chip
  chipEdge: Color(0xFFB7E4C7),
  chipText: Color(0xFF1E7A46),
  selectedFill: Color(0xFFE3F3E8), // selected category row
  screenBg: Color(0xFFF4F6F8),
  cardBorder: Color(0xFFE6E9EE),
  fieldBorder: Color(0xFFE2E6EB),
  fieldFill: Color(0xFFF9FAFB),
  hairline: Color(0xFFF2F4F7),
  headerTint: Color(0xFFF3F7FD),
  textStrong: Color(0xFF101828),
  textMuted: Color(0xFF667085),
  textSecondary: Color(0xFF475467),
  chipGreenFill: Color(0xFFE7F6EE),
  chipGreenText: Color(0xFF0F7A43),
  chipBlueFill: Color(0xFFE8F0FC),
  chipBlueText: Color(0xFF1A56A8),
  chipAmberFill: Color(0xFFFEF0C7),
  chipAmberText: Color(0xFF93370D),
  chipRedFill: Color(0xFFFEE4E2),
  chipRedText: Color(0xFFB42318),
  chipGreyFill: Color(0xFFEEF0F3),
  chipGreyText: Color(0xFF344054),
  chipPurpleFill: Color(0xFFF0EBFF),
  chipPurpleText: Color(0xFF5925DC),
  amountGreen: Color(0xFF1E9E5A),
  amountAmber: Color(0xFFB54708),
  amountRed: Color(0xFFB42318),
  aurora: [Color(0xFFFAFAFA), Color(0xFFFAFAFA), Color(0xFFFAFAFA)],
);

/// Full-bleed app background with a soft accent bloom. Wrap screen bodies in
/// this to get the signature look behind the content.
class AppBackground extends StatelessWidget {
  final Widget child;
  const AppBackground({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    // Flat monochrome systemGroupedBackground — iOS chrome has no bloom.
    return DecoratedBox(
      decoration: BoxDecoration(color: AppDesign.bg),
      child: child,
    );
  }
}

/// Premium card: white fill with subtle border and soft shadow.
/// Direction B aesthetic — Linear/Vercel clean card surface.
class GlassCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final VoidCallback? onTap;
  final Gradient? gradient;
  final BoxBorder? border;

  /// Overrides the default neutral [AppDesign.cardShadow] — hero surfaces
  /// use this for a soft accent-tinted glow.
  final List<BoxShadow>? shadow;

  const GlassCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
    this.radius = AppDesign.radiusCard,
    this.onTap,
    this.gradient,
    this.border,
    this.shadow,
  });

  @override
  Widget build(BuildContext context) {
    final borderRadius = BorderRadius.circular(radius);
    // Inventory-look cards carry a 1px hairline stroke in BOTH modes —
    // the pale surfaces need the edge to read on the light canvas, and the
    // same stroke keeps dark cards defined.
    final effectiveBorder = border ?? Border.all(color: AppDesign.stroke);
    final decoration = BoxDecoration(
      borderRadius: borderRadius,
      gradient: gradient ?? AppDesign.glassFill,
      border: effectiveBorder,
      boxShadow: shadow ?? AppDesign.cardShadow(),
    );

    Widget content = Padding(padding: padding, child: child);

    // A transparent Material gives any inner InkWell / ListTile / Checkbox a
    // valid ink host without covering the card background behind it.
    // Direction B: cards use subtle borders + shadows, not frosted glass.
    // No backdrop blur. Tap handled by [Pressable].
    content = Material(
      type: MaterialType.transparency,
      child: onTap == null ? content : Pressable(onTap: onTap, child: content),
    );

    return DecoratedBox(decoration: decoration, child: content);
  }
}

/// iOS press feedback: a subtle 98% scale-down while touched, springing back
/// on release. Wrap any tappable surface in this instead of a bare
/// GestureDetector/InkWell when ripple feedback would look off-platform.
class Pressable extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final BorderRadius? borderRadius;

  const Pressable({
    super.key,
    required this.child,
    this.onTap,
    this.borderRadius,
  });

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable>
    with SingleTickerProviderStateMixin {
  /// One controller drives the whole press: tweened down fast on touch-down,
  /// then sprung back to rest on release — the subtle physical "give" iOS
  /// buttons have. Under-damped just enough for a 3–4% overshoot.
  late final AnimationController _scale = AnimationController(
    vsync: this,
    value: 1,
  );

  @override
  void dispose() {
    _scale.dispose();
    super.dispose();
  }

  void _setPressed(bool value) {
    // A null onTap means "disabled": no press feedback, matching button
    // convention everywhere else in the app.
    if (widget.onTap == null) return;
    if (value) {
      _scale.animateTo(
        0.97,
        duration: const Duration(milliseconds: 110),
        curve: Curves.easeOutCubic,
      );
    } else {
      _scale.animateWith(
        SpringSimulation(
          const SpringDescription(mass: 1, stiffness: 420, damping: 30),
          _scale.value,
          1,
          0,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onTapDown: (_) => _setPressed(true),
      onTapUp: (_) => _setPressed(false),
      onTapCancel: () => _setPressed(false),
      child: AnimatedBuilder(
        animation: _scale,
        builder: (context, child) =>
            Transform.scale(scale: _scale.value, child: child),
        child: widget.child,
      ),
    );
  }
}

/// iOS filled (systemBlue) pill button — flat fill, no glow, press-scale.
class GlowButton extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool expanded;
  final double height;

  const GlowButton({
    super.key,
    required this.label,
    this.onPressed,
    this.icon,
    this.expanded = true,
    this.height = 52,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    return Pressable(
      onTap: onPressed,
      child: SizedBox(
        width: expanded ? double.infinity : null,
        height: height,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppDesign.radiusButton),
            gradient: AppDesign.buttonGradient,
          ),
          child: Material(
            type: MaterialType.transparency,
            child: Opacity(
              opacity: enabled ? 1 : 0.5,
              child: Center(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (icon != null) ...[
                      Icon(icon, color: AppDesign.onBlue, size: 19),
                      const SizedBox(width: 8),
                    ],
                    Text(
                      label,
                      style: const TextStyle(
                        color: AppDesign.onBlue,
                        fontWeight: FontWeight.w700,
                        fontSize: 15.5,
                        letterSpacing: 0.1,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Pill segmented control (e.g. Daily / Weekly / Monthly).
class PillTabs extends StatelessWidget {
  final List<String> labels;
  final int selected;
  final ValueChanged<int> onSelect;
  final double height;

  const PillTabs({
    super.key,
    required this.labels,
    required this.selected,
    required this.onSelect,
    this.height = 44,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      height: height,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: AppDesign.tabTrack,
        borderRadius: BorderRadius.circular(AppDesign.radiusPill),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // The selection pill slides to the tapped segment instead of
          // snapping — iOS segmented-control motion. Each Expanded label
          // occupies exactly one segment width, so the pill's left/width
          // track the same geometry.
          final segmentWidth = (constraints.maxWidth - 8) / labels.length;
          // `selected` may be -1 to mean "nothing chosen yet" (the New Sale
          // payment step starts unselected). The pill must then be invisible
          // and parked on the first segment rather than sliding off the
          // control: `left` is clamped so no segment is ever half-covered.
          final bool anySelected = selected >= 0;
          final int pillIndex = anySelected ? selected : 0;
          return Stack(
            children: [
              AnimatedPositioned(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                left: pillIndex * segmentWidth,
                top: 0,
                bottom: 0,
                width: segmentWidth,
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 160),
                  opacity: anySelected ? 1 : 0,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(AppDesign.radiusPill),
                      color: AppDesign.blue,
                    ),
                  ),
                ),
              ),
              Row(
                children: [
                  for (var i = 0; i < labels.length; i++)
                    Expanded(
                      child: Pressable(
                        onTap: () => onSelect(i),
                        child: Center(
                          child: AnimatedDefaultTextStyle(
                            duration: const Duration(milliseconds: 180),
                            style: TextStyle(
                              color: i == selected
                                  ? AppDesign.onBlue
                                  : AppDesign.textLo,
                              fontWeight: FontWeight.w600,
                              fontSize: 13,
                            ),
                            child: Text(labels[i]),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Circular translucent icon chip (feature rows, quick actions).
class IconChip extends StatelessWidget {
  final IconData icon;
  final double size;
  final Color? color;
  const IconChip({super.key, required this.icon, this.size = 40, this.color});

  @override
  Widget build(BuildContext context) {
    final c = color ?? AppDesign.blue;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: c.withValues(alpha: AppDesign.isDark ? 0.16 : 0.10),
        border: Border.all(color: c.withValues(alpha: 0.20)),
      ),
      child: Icon(icon, size: size * 0.46, color: color ?? AppDesign.accent),
    );
  }
}

/// Small up/down trend chip (e.g. "+18%" green, "-6%" red).
class TrendChip extends StatelessWidget {
  final double percent;
  const TrendChip({super.key, required this.percent});

  @override
  Widget build(BuildContext context) {
    final up = percent >= 0;
    final color = up ? AppDesign.success : AppDesign.danger;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            up
                ? CupertinoIcons.arrow_up_right
                : CupertinoIcons.arrow_down_right,
            size: 13,
            color: color,
          ),
          const SizedBox(width: 3),
          Text(
            '${up ? '+' : ''}${percent.toStringAsFixed(0)}%',
            style: TextStyle(
              color: color,
              fontSize: 11,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

/// The letter shown inside an account avatar.
///
/// Till identities are phone numbers, so the first character is usually a
/// digit -- "0" reads as a broken counter, not a person. Digits and the
/// punctuation of a formatted phone number fall back to a person glyph; any
/// real letter (Amharic included) is a meaningful initial.
///
/// Lives here rather than in a shell: the native shell (main.dart) and the web
/// shell (app_shell.dart) each draw their own sidebar.
class IdentityAvatar extends StatelessWidget {
  final String identity;
  final double fontSize;

  const IdentityAvatar({super.key, required this.identity, this.fontSize = 13});

  @override
  Widget build(BuildContext context) {
    final trimmed = identity.trim();
    final first = trimmed.isEmpty ? '' : trimmed[0];
    final initial = RegExp(r'[0-9+\-()\s]').hasMatch(first)
        ? null
        : first.toUpperCase();

    if (initial == null) {
      return Icon(
        CupertinoIcons.person_fill,
        size: fontSize + 4,
        color: AppDesign.onBlue,
      );
    }
    return Text(
      initial,
      style: TextStyle(
        color: AppDesign.onBlue,
        fontWeight: FontWeight.w700,
        fontSize: fontSize,
      ),
    );
  }
}

/// Section header with an optional trailing "View all" action.
class SectionHeader extends StatelessWidget {
  final String title;
  final String? actionLabel;
  final VoidCallback? onAction;
  const SectionHeader({
    super.key,
    required this.title,
    this.actionLabel,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: TextStyle(
              color: AppDesign.textHi,
              fontSize: 15,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.2,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        ),
        if (actionLabel != null)
          Pressable(
            onTap: onAction,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Text(
                actionLabel!,
                style: TextStyle(
                  color: AppDesign.accent,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// Compact period selector used by the dashboard and history screens. Lists
/// the [ReportPeriod] presets; picking `Custom` opens a date-range picker and
/// reports the chosen range back through [onChanged].
class PeriodDropdown extends StatelessWidget {
  final ReportPeriod value;
  final DateTimeRange? customRange;
  final void Function(ReportPeriod period, DateTimeRange? customRange)
  onChanged;

  const PeriodDropdown({
    super.key,
    required this.value,
    this.customRange,
    required this.onChanged,
  });

  // Compact date stamp for the custom-range label (MM/DD, not full ISO), so
  // the picker stays short and does not wrap on narrow phones.
  static String _fmt(DateTime d) => formatDayMonthShort(d);

  String get _label {
    if (value == ReportPeriod.custom) {
      final r = customRange;
      return r == null ? 'Custom' : '${_fmt(r.start)}\u2013${_fmt(r.end)}';
    }
    return value.label;
  }

  @override
  Widget build(BuildContext context) {
    return Pressable(
      onTap: () async {
        final picked = await showAnchoredPanel<ReportPeriod>(
          context: context,
          panelBuilder: (panelContext, close) =>
              AnchoredOptionsPanel<ReportPeriod>(
                options: [
                  for (final p in ReportPeriod.values)
                    AnchoredOption(
                      value: p,
                      title: p.label,
                      selected: p == value,
                    ),
                ],
                close: close,
              ),
        );
        if (picked == null) return;
        if (picked != ReportPeriod.custom) {
          onChanged(picked, null);
          return;
        }
        if (!context.mounted) return;
        final now = DateTime.now();
        final range = await showDateRangePicker(
          context: context,
          firstDate: DateTime(2020),
          lastDate: DateTime(now.year + 1, 12, 31),
          initialDateRange:
              customRange ??
              DateTimeRange(
                start: DateTime(
                  now.year,
                  now.month,
                  now.day,
                ).subtract(const Duration(days: 6)),
                end: DateTime(now.year, now.month, now.day),
              ),
        );
        if (range != null) onChanged(ReportPeriod.custom, range);
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: AppDesign.card,
          borderRadius: BorderRadius.circular(AppDesign.radiusButton),
          border: Border.all(color: AppDesign.stroke),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(CupertinoIcons.calendar, size: 14, color: AppDesign.textLo),
            const SizedBox(width: 5),
            Text(
              _label,
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 2),
            Icon(
              CupertinoIcons.chevron_down,
              size: 12,
              color: AppDesign.textLo,
            ),
          ],
        ),
      ),
    );
  }
}

/// One-shot entrance: fade + a few-pixel rise with an ease-out settle, the
/// quiet motion iOS lists use when content arrives. Purely visual — the
/// widget occupies its final layout box from the first frame, so wrapping a
/// list item never shifts its neighbours. [delay] staggers siblings.
class FadeSlideIn extends StatefulWidget {
  final Widget child;
  final Duration delay;
  final Duration duration;

  const FadeSlideIn({
    super.key,
    required this.child,
    this.delay = Duration.zero,
    this.duration = const Duration(milliseconds: 340),
  });

  @override
  State<FadeSlideIn> createState() => _FadeSlideInState();
}

class _FadeSlideInState extends State<FadeSlideIn>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.duration,
  );
  late final Animation<double> _opacity = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOut,
  );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: const Offset(0, 0.05),
    end: Offset.zero,
  ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic));

  @override
  void initState() {
    super.initState();
    if (widget.delay == Duration.zero) {
      _controller.forward();
    } else {
      Future<void>.delayed(widget.delay, () {
        if (mounted) _controller.forward();
      });
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _opacity,
      child: SlideTransition(position: _slide, child: widget.child),
    );
  }
}

/// iOS large-title navigation header, used as a pinned sliver inside a
/// [CustomScrollView]. The 34pt title sits in an expanded zone below the nav
/// row; scrolling collapses the header to a frosted 44pt bar whose small
/// title fades in — the same motion as UINavigationBar with
/// .largeTitleDisplayMode(.automatic).
///
/// Usage inside `slivers:`:
/// ```dart
/// IosLargeTitle.sliver(context,
///     title: 'Dashboard',
///     actions: [IconButton(...)])
/// ```
class IosLargeTitle {
  IosLargeTitle._();

  static const double _navHeight = 44;
  static const double _largeHeight = 48;

  static Widget sliver(
    BuildContext context, {
    required String title,
    List<Widget> actions = const [],
    bool? showBackButton,
  }) {
    // Pushed screens built on this header (Register History, Sales by Day,
    // Audit) had no way out but the system back button. iOS puts a back
    // chevron in the nav zone, so imply one whenever this route can pop --
    // tab screens sit at the root, so they stay clean.
    final canPop = showBackButton ?? Navigator.of(context).canPop();
    return SliverPersistentHeader(
      pinned: true,
      delegate: _IosLargeTitleDelegate(
        title: title,
        actions: actions,
        topPad: MediaQuery.paddingOf(context).top,
        onBack: canPop ? () => Navigator.of(context).maybePop() : null,
      ),
    );
  }
}

class _IosLargeTitleDelegate extends SliverPersistentHeaderDelegate {
  _IosLargeTitleDelegate({
    required this.title,
    required this.actions,
    required this.topPad,
    this.onBack,
  });

  final String title;
  final List<Widget> actions;
  final double topPad;

  /// Non-null when this route can pop; draws the iOS back chevron.
  final VoidCallback? onBack;

  static const double _navH = IosLargeTitle._navHeight;
  static const double _largeH = IosLargeTitle._largeHeight;

  @override
  double get minExtent => topPad + _navH;

  @override
  double get maxExtent => topPad + _navH + _largeH;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    final t = (shrinkOffset / _largeH).clamp(0.0, 1.0);
    // Smoothstep so the crossfade eases at both ends like UIKit's.
    final s = t * t * (3 - 2 * t);

    // The collapsed bar materialises over the app-bar surface as the large
    // title collapses into it — the same lavender/charcoal the pushed
    // screens use.
    final scrimAlpha = AppDesign.isDark ? 0.55 + 0.40 * s : 0.60 + 0.35 * s;
    final scrim = AppDesign.appBar;

    // The large title shrinks toward its bottom-left corner — the iOS
    // collapse — while the small bar title fades in at the top.
    final largeOpacity = s < 0.65
        ? 1.0
        : (1 - (s - 0.65) / 0.35).clamp(0.0, 1.0);

    return ClipRect(
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
        child: Container(
          color: scrim.withValues(alpha: scrimAlpha),
          padding: EdgeInsets.only(top: topPad),
          child: SizedBox(
            height: _navH + _largeH,
            child: Stack(
              children: [
                // Back chevron for pushed routes, in the nav zone above the
                // large title (iOS keeps the large title at the margin).
                if (onBack != null)
                  Positioned(
                    left: 4,
                    top: 0,
                    height: _navH,
                    child: IconButton(
                      tooltip: MaterialLocalizations.of(context)
                          .backButtonTooltip,
                      icon: const Icon(CupertinoIcons.chevron_back),
                      color: AppDesign.accent,
                      onPressed: onBack,
                    ),
                  ),
                // Small collapsed title, left-aligned like the old AppBar.
                Positioned(
                  left: onBack != null ? 48 : 16,
                  right: 72,
                  top: 0,
                  height: _navH,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Opacity(
                      opacity: s,
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppDesign.textHi,
                          fontSize: 16.5,
                          fontWeight: FontWeight.w600,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    ),
                  ),
                ),
                // Large title: 22pt bold per the inventory page header,
                // tight tracking, collapses upward.
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: 6,
                  child: Opacity(
                    opacity: largeOpacity,
                    child: Transform.scale(
                      scale: 1 - 0.45 * s,
                      alignment: Alignment.bottomLeft,
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppDesign.textHi,
                          fontSize: 22,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.4,
                          height: 1.15,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    ),
                  ),
                ),
                // Trailing actions stay in the nav zone, always visible —
                // same slot the old AppBar actions occupied.
                Positioned(
                  right: 4,
                  top: 0,
                  height: _navH,
                  child: Row(mainAxisSize: MainAxisSize.min, children: actions),
                ),
                // Hairline separator that fades in once collapsed.
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: _largeH - 0.5,
                  child: Opacity(
                    opacity: s,
                    child: Container(height: 0.5, color: AppDesign.stroke),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  bool shouldRebuild(_IosLargeTitleDelegate oldDelegate) => true;
}

// ---------------------------------------------------------------------------
// Anchored dropdown panels
// ---------------------------------------------------------------------------

/// Shows [panelBuilder] in an overlay anchored to the render box of
/// [context] — the compact dropdown used for store/product/unit pickers.
///
/// The panel opens below the anchor, flips above when there is more room
/// above, is capped at [maxHeight], matches the anchor width unless [width]
/// overrides it, and dismisses on an outside tap. [panelBuilder] receives a
/// `close` callback that completes the returned future with the picked
/// value (or null on dismiss).
Future<T?> showAnchoredPanel<T>({
  required BuildContext context,
  required Widget Function(BuildContext context, void Function(T? value) close)
  panelBuilder,
  double? width,
  double maxHeight = 340,
}) {
  if (!context.mounted) return Future<T?>.value();
  final anchorBox = context.findRenderObject();
  if (anchorBox is! RenderBox || !anchorBox.hasSize) {
    return Future<T?>.value();
  }
  final navigator = Navigator.of(context);
  final overlayBox = navigator.overlay?.context.findRenderObject();
  if (overlayBox is! RenderBox) return Future<T?>.value();

  final anchorTopLeft = anchorBox.localToGlobal(
    Offset.zero,
    ancestor: overlayBox,
  );
  final anchorSize = anchorBox.size;
  final screen = MediaQuery.of(context).size;
  const gap = 4.0;
  const edge = 8.0;

  // Panels stay compact: capped at ~380px even when the anchor field spans
  // the full width, floored at 200px so option rows keep a usable tap
  // target on narrow pill triggers.
  final maxPanelWidth = screen.width - edge * 2;
  final widthCap = maxPanelWidth < 380 ? maxPanelWidth : 380.0;
  final minPanelWidth = widthCap < 200 ? widthCap : 200.0;
  final panelWidth = (width ?? anchorSize.width)
      .clamp(minPanelWidth, widthCap)
      .toDouble();
  final left = anchorTopLeft.dx
      .clamp(edge, screen.width - panelWidth - edge)
      .toDouble();
  final spaceBelow =
      screen.height - anchorTopLeft.dy - anchorSize.height - gap - edge;
  final spaceAbove = anchorTopLeft.dy - gap - edge;
  final openAbove = spaceBelow < 140 && spaceAbove > spaceBelow;
  final availHeight = (openAbove ? spaceAbove : spaceBelow)
      .clamp(80.0, maxHeight)
      .toDouble();

  return navigator.push(
    AnchoredRoute<T>(
      left: left,
      top: openAbove ? null : anchorTopLeft.dy + anchorSize.height + gap,
      bottom: openAbove ? screen.height - anchorTopLeft.dy + gap : null,
      width: panelWidth,
      builder: (context, close) => Container(
        constraints: BoxConstraints(maxHeight: availHeight),
        decoration: BoxDecoration(
          color: AppDesign.card,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppDesign.stroke),
          boxShadow: AppDesign.cardShadow(),
        ),
        child: panelBuilder(context, close),
      ),
    ),
  );
}

/// A small panel beside what opened it. A route of its own, so Back, Escape
/// and a tap beside it close the panel and not the page below, whatever that
/// page does with Back.
class AnchoredRoute<T> extends PopupRoute<T> {
  final double left, width;
  final double? top, bottom;
  final Widget Function(BuildContext context, bool Function([T? value]) close)
  builder;

  AnchoredRoute({
    required this.left,
    required this.width,
    required this.builder,
    this.top,
    this.bottom,
  });

  @override
  bool get barrierDismissible => true;
  @override
  Color? get barrierColor => null;
  @override
  String get barrierLabel => 'Close';
  @override
  Duration get transitionDuration => Duration.zero;

  // False when it was closed already: a second quick tap does nothing.
  bool _close([T? value]) {
    if (!isCurrent) return false;
    navigator!.pop(value);
    return true;
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => Stack(
    children: [
      Positioned(
        left: left,
        top: top,
        bottom: bottom,
        width: width,
        child: Material(
          type: MaterialType.transparency,
          child: builder(context, _close),
        ),
      ),
    ],
  );
}

/// One selectable row inside an [AnchoredOptionsPanel].
class AnchoredOption<T> {
  const AnchoredOption({
    required this.value,
    required this.title,
    this.subtitle,
    this.selected = false,
    this.leading,
    this.color,
  });

  final T value;
  final String title;
  final String? subtitle;
  final bool selected;

  /// Optional widget rendered before the title (e.g. a status icon).
  final Widget? leading;

  /// Optional title color override (defaults to [AppDesign.textHi]).
  final Color? color;
}

/// Compact option list for [showAnchoredPanel]: tight rows, optional
/// subtitle, accent check on the selected entry. With [searchable] a filter
/// field pins to the top and narrows the list by title/subtitle — use it for
/// long catalog pickers.
class AnchoredOptionsPanel<T> extends StatefulWidget {
  const AnchoredOptionsPanel({
    super.key,
    required this.options,
    required this.close,
    this.searchable = false,
    this.searchHint = 'Search…',
  });

  final List<AnchoredOption<T>> options;
  final void Function(T? value) close;
  final bool searchable;
  final String searchHint;

  @override
  State<AnchoredOptionsPanel<T>> createState() =>
      _AnchoredOptionsPanelState<T>();
}

class _AnchoredOptionsPanelState<T> extends State<AnchoredOptionsPanel<T>> {
  final TextEditingController _query = TextEditingController();

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  List<AnchoredOption<T>> get _visible {
    final q = _query.text.trim().toLowerCase();
    if (q.isEmpty) return widget.options;
    return [
      for (final o in widget.options)
        if (o.title.toLowerCase().contains(q) ||
            (o.subtitle?.toLowerCase().contains(q) ?? false))
          o,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final options = _visible;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.searchable)
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
            child: TextField(
              controller: _query,
              autofocus: true,
              onChanged: (_) => setState(() {}),
              style: TextStyle(color: AppDesign.textHi, fontSize: 13),
              decoration: InputDecoration(
                hintText: widget.searchHint,
                hintStyle: TextStyle(
                  color: AppDesign.textLo.withValues(alpha: 0.55),
                  fontSize: 13,
                ),
                isDense: true,
                filled: true,
                fillColor: AppDesign.cardSoft,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                prefixIcon: Icon(
                  CupertinoIcons.search,
                  size: 15,
                  color: AppDesign.textLo,
                ),
                prefixIconConstraints: const BoxConstraints(
                  minWidth: 30,
                  minHeight: 30,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: AppDesign.stroke),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: AppDesign.stroke),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: AppDesign.accent),
                ),
              ),
            ),
          ),
        Flexible(
          child: options.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    'No matches',
                    style: TextStyle(color: AppDesign.textLo, fontSize: 13),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  shrinkWrap: true,
                  itemCount: options.length,
                  itemBuilder: (context, i) {
                    final option = options[i];
                    return InkWell(
                      onTap: () => widget.close(option.value),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Row(
                                children: [
                                  if (option.leading != null) ...[
                                    option.leading!,
                                    const SizedBox(width: 8),
                                  ],
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          option.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color:
                                                option.color ??
                                                AppDesign.textHi,
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                        if (option.subtitle != null)
                                          Text(
                                            option.subtitle!,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: AppDesign.textLo,
                                              fontSize: 11,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (option.selected)
                              Icon(
                                CupertinoIcons.checkmark,
                                size: 15,
                                color: AppDesign.accent,
                              ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

/// Internal wrapper so a null option [value] is distinguishable from a
/// dismissed panel inside [AppDropdownField].
class _AnchoredChoice<T> {
  const _AnchoredChoice(this.option);
  final AnchoredOption<T> option;
}

/// Compact anchored dropdown — a drop-in replacement for
/// [DropdownButtonFormField] that opens the shared [showAnchoredPanel]
/// option list instead of the Material dropdown menu.
///
/// [value] is fully controlled (like [DropdownButtonFormField]'s
/// `initialValue` + parent state) and [onChanged] fires after the field
/// records the pick, so `setState` in the parent refreshes dependents.
/// [validator]/[onSaved]/[autovalidateMode] behave exactly like a
/// [FormField]. The [options] `selected` flags are ignored — the
/// checkmark is derived from the current value. Tapping the field opens a
/// compact panel anchored to it; tapping outside dismisses without
/// changing the value.
class AppDropdownField<T> extends StatelessWidget {
  const AppDropdownField({
    super.key,
    required this.value,
    required this.options,
    this.onChanged,
    this.hint,
    this.prefixIcon,
    this.enabled = true,
    this.dense = false,
    this.validator,
    this.onSaved,
    this.autovalidateMode,
    this.searchable = false,
    this.searchHint,
  });

  /// Currently selected option value (null = nothing selected).
  final T? value;

  /// Selectable entries, in display order.
  final List<AnchoredOption<T>> options;

  /// Called with the picked value after the field updates.
  final ValueChanged<T?>? onChanged;

  /// Placeholder shown while no option is selected.
  final String? hint;

  /// Optional leading icon inside the field face.
  final IconData? prefixIcon;

  /// When false the field ignores taps (mirrors `onChanged: null`).
  final bool enabled;

  /// Tighter padding/font for inline filter rows.
  final bool dense;

  final FormFieldValidator<T>? validator;
  final FormFieldSetter<T>? onSaved;
  final AutovalidateMode? autovalidateMode;

  /// When true the option panel shows a filter field — use for long lists.
  final bool searchable;
  final String? searchHint;

  @override
  Widget build(BuildContext context) {
    // The inner FormField is keyed by [value] so an external value change
    // (e.g. a product switch resetting the unit) re-seeds the field state,
    // while picks flow back through [onChanged] and re-key identically.
    return FormField<T>(
      key: ValueKey(value),
      initialValue: value,
      validator: validator,
      onSaved: onSaved,
      autovalidateMode: autovalidateMode,
      builder: (state) {
        AnchoredOption<T>? selected;
        for (final option in options) {
          if (option.value == state.value) {
            selected = option;
            break;
          }
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Pressable(
              onTap: enabled
                  ? () async {
                      await showAnchoredPanel<_AnchoredChoice<T>>(
                        context: state.context,
                        panelBuilder: (panelContext, close) =>
                            AnchoredOptionsPanel<_AnchoredChoice<T>>(
                              searchable: searchable,
                              searchHint: searchHint ?? 'Search…',
                              options: [
                                for (final option in options)
                                  AnchoredOption<_AnchoredChoice<T>>(
                                    value: _AnchoredChoice(option),
                                    title: option.title,
                                    subtitle: option.subtitle,
                                    leading: option.leading,
                                    color: option.color,
                                    selected: option.value == state.value,
                                  ),
                              ],
                              close: (choice) {
                                if (choice != null && state.mounted) {
                                  state.didChange(choice.option.value);
                                  onChanged?.call(choice.option.value);
                                }
                                close(choice);
                              },
                            ),
                      );
                    }
                  : null,
              child: Container(
                padding: EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: dense ? 7 : 10,
                ),
                decoration: BoxDecoration(
                  color: AppDesign.cardSoft,
                  borderRadius: BorderRadius.circular(AppDesign.radiusCard),
                  border: Border.all(color: AppDesign.stroke),
                ),
                child: Row(
                  children: [
                    if (prefixIcon != null) ...[
                      Icon(prefixIcon, size: 18, color: AppDesign.textLo),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: Text(
                        selected?.title ?? hint ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: selected != null
                              ? AppDesign.textHi
                              : AppDesign.textLo.withValues(alpha: 0.55),
                          fontSize: dense ? 12.5 : 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    Icon(
                      CupertinoIcons.chevron_down,
                      size: 14,
                      color: AppDesign.textLo,
                    ),
                  ],
                ),
              ),
            ),
            if (state.hasError)
              Padding(
                padding: const EdgeInsets.only(top: 4, left: 4),
                child: Text(
                  state.errorText!,
                  style: TextStyle(color: AppDesign.danger, fontSize: 11),
                ),
              ),
          ],
        );
      },
    );
  }
}
