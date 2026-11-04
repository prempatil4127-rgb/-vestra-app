import 'package:flutter/material.dart';

/// Vestra palette: deep plum ink, magenta accent, saffron for drones. Same roles in light and dark.
@immutable
class VestraColors extends ThemeExtension<VestraColors> {
  const VestraColors({
    required this.bg,
    required this.surface,
    required this.ink,
    required this.muted,
    required this.line,
    required this.accent,
    required this.onAccent,
    required this.drone,
    required this.ok,
    required this.warn,
    required this.danger,
    required this.tint,
  });

  final Color bg, surface, ink, muted, line, accent, onAccent, drone, ok, warn, danger, tint;

  static const light = VestraColors(
    bg: Color(0xFFFBF6F4),
    surface: Color(0xFFFFFFFF),
    ink: Color(0xFF24152B),
    muted: Color(0xFF7A6A7D),
    line: Color(0xFFEADFE3),
    accent: Color(0xFFD6246E),
    onAccent: Color(0xFFFFFFFF),
    // Status colours are text as often as fills: darkened to keep 4.5:1 on white and on their own pill wash.
    drone: Color(0xFF88590A),
    ok: Color(0xFF16704D),
    warn: Color(0xFF8F5600),
    danger: Color(0xFFC62828),
    tint: Color(0xFFFBEAF1),
  );

  static const dark = VestraColors(
    bg: Color(0xFF150D19),
    surface: Color(0xFF22172A),
    ink: Color(0xFFF5ECF2),
    muted: Color(0xFFAD9CB0),
    line: Color(0xFF3A2C41),
    accent: Color(0xFFFF4F93),
    onAccent: Color(0xFF1A0A12),
    drone: Color(0xFFFFB84A),
    ok: Color(0xFF3FCF95),
    warn: Color(0xFFFFB547),
    danger: Color(0xFFFF6B6B),
    tint: Color(0xFF3A1A2C),
  );

  @override
  VestraColors copyWith() => this;

  @override
  VestraColors lerp(ThemeExtension<VestraColors>? other, double t) => t < 0.5 || other is! VestraColors ? this : other;
}

extension VestraContext on BuildContext {
  VestraColors get colors => Theme.of(this).extension<VestraColors>()!;
  TextTheme get text => Theme.of(this).textTheme;
}

/// Hindi and Marathi text falls back to Noto Sans Devanagari (the Latin fonts have no Devanagari letters).
const devanagari = ['Noto Sans Devanagari'];

/// Numbers that line up (prices, timers, codes).
TextStyle mono(BuildContext context, {double size = 14, FontWeight weight = FontWeight.w500, Color? color}) => TextStyle(
    fontFamily: 'JetBrains Mono', package: 'vestra_core', fontFamilyFallback: devanagari, fontSize: size, fontWeight: weight,
    color: color ?? context.colors.ink, fontFeatures: const [FontFeature.tabularFigures()]);

/// Big friendly headings: occasions, edits and stories. Sized for the old serif, so scaled to read the same.
TextStyle editorial(BuildContext context, {double size = 26, bool italic = false, Color? color}) => TextStyle(
    fontFamily: 'Nunito', package: 'vestra_core', fontFamilyFallback: devanagari, fontSize: size * 0.84,
    fontWeight: FontWeight.w800, fontStyle: italic ? FontStyle.italic : FontStyle.normal, height: 1.12, letterSpacing: -0.3,
    color: color ?? context.colors.ink);

/// The festival display face, for the title in the Diwali artwork only.
TextStyle festiveDisplay(BuildContext context, {double size = 32, Color? color}) => TextStyle(
    fontFamily: 'Instrument Serif', package: 'vestra_core', fontFamilyFallback: devanagari, fontSize: size,
    fontWeight: FontWeight.w400, height: 1.05, color: color ?? context.colors.ink);

ThemeData vestraTheme(Brightness brightness) {
  final c = brightness == Brightness.dark ? VestraColors.dark : VestraColors.light;
  final body = ThemeData(brightness: brightness, fontFamily: 'Nunito', fontFamilyFallback: devanagari, package: 'vestra_core')
      .textTheme
      .apply(bodyColor: c.ink, displayColor: c.ink);
  TextStyle display(double size, [FontWeight w = FontWeight.w800]) =>
      TextStyle(fontFamily: 'Nunito', package: 'vestra_core', fontFamilyFallback: devanagari, fontSize: size, fontWeight: w, color: c.ink,
          height: 1.1, letterSpacing: -0.3);
  final text = body.copyWith(
    displaySmall: display(32),
    headlineMedium: display(26),
    headlineSmall: display(22),
    titleLarge: display(19, FontWeight.w700),
    titleMedium: body.titleMedium?.copyWith(fontWeight: FontWeight.w700, fontSize: 16),
    titleSmall: body.titleSmall?.copyWith(fontWeight: FontWeight.w700, fontSize: 14),
    bodyLarge: body.bodyLarge?.copyWith(fontSize: 16, height: 1.45),
    bodyMedium: body.bodyMedium?.copyWith(fontSize: 14, height: 1.45),
    bodySmall: body.bodySmall?.copyWith(fontSize: 12.5, color: c.muted, height: 1.4),
    labelLarge: body.labelLarge?.copyWith(fontWeight: FontWeight.w700, fontSize: 15),
    labelSmall: body.labelSmall?.copyWith(fontWeight: FontWeight.w700, fontSize: 12, letterSpacing: 0.8, color: c.muted),
  );
  final scheme = ColorScheme(
    brightness: brightness,
    primary: c.accent,
    onPrimary: c.onAccent,
    secondary: c.ink,
    onSecondary: c.bg,
    error: c.danger,
    onError: Colors.white,
    surface: c.surface,
    onSurface: c.ink,
    surfaceContainerHighest: c.line,
    outline: c.line,
    outlineVariant: c.line,
  );
  final radius = BorderRadius.circular(14);
  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: c.bg,
    textTheme: text,
    extensions: [c],
    appBarTheme: AppBarTheme(
      backgroundColor: c.bg,
      foregroundColor: c.ink,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleTextStyle: text.titleLarge,
    ),
    cardTheme: CardThemeData(
      color: c.surface,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
    ),
    dividerTheme: DividerThemeData(color: c.line, space: 1, thickness: 1),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: c.accent,
        foregroundColor: c.onAccent,
        disabledBackgroundColor: c.line,
        minimumSize: const Size(64, 52),
        textStyle: text.labelLarge,
        shape: RoundedRectangleBorder(borderRadius: radius),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: c.ink,
        minimumSize: const Size(64, 48),
        side: BorderSide(color: c.line, width: 1.5),
        textStyle: text.labelLarge,
        shape: RoundedRectangleBorder(borderRadius: radius),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(foregroundColor: c.accent, textStyle: text.labelLarge),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: c.surface,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      hintStyle: text.bodyMedium?.copyWith(color: c.muted),
      border: OutlineInputBorder(borderRadius: radius, borderSide: BorderSide(color: c.line)),
      enabledBorder: OutlineInputBorder(borderRadius: radius, borderSide: BorderSide(color: c.line)),
      focusedBorder: OutlineInputBorder(borderRadius: radius, borderSide: BorderSide(color: c.accent, width: 2)),
      errorBorder: OutlineInputBorder(borderRadius: radius, borderSide: BorderSide(color: c.danger)),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: c.surface,
      selectedColor: c.ink,
      labelStyle: text.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
      secondaryLabelStyle: text.bodyMedium?.copyWith(fontWeight: FontWeight.w600, color: c.bg),
      side: BorderSide(color: c.line),
      shape: const StadiumBorder(),
      showCheckmark: false,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: c.bg,
      showDragHandle: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: c.ink,
      contentTextStyle: text.bodyMedium?.copyWith(color: c.bg),
      shape: RoundedRectangleBorder(borderRadius: radius),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: c.surface,
      indicatorColor: c.tint,
      labelTextStyle: WidgetStatePropertyAll(text.labelSmall?.copyWith(letterSpacing: 0.2)),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? c.onAccent : c.muted),
      trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? c.accent : c.line),
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: c.accent, linearTrackColor: c.line),
  );
}
