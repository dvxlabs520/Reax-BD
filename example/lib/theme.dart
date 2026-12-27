import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// The typeface for keys, values and code. Bundled, because not every
/// platform has a fixed-width font to fall back on.
const String monoFont = 'RobotoMono';

/// The colors the example needs beyond the color scheme.
@immutable
class ExampleColors extends ThemeExtension<ExampleColors> {
  /// Creates the extra colors.
  const ExampleColors({
    required this.fresh,
    required this.onFresh,
    required this.code,
    required this.onCode,
    required this.codeComment,
    required this.codeString,
    required this.codeKeyword,
    required this.codeError,
  });

  /// Marks data that has just been written, and nothing else.
  final Color fresh;

  /// Text on [fresh].
  final Color onFresh;

  /// Background of code and output.
  final Color code;

  /// Plain text on [code].
  final Color onCode;

  /// Comments, and anything secondary, on [code].
  final Color codeComment;

  /// Strings, and what went well, on [code].
  final Color codeString;

  /// Keywords and numbers, and warnings, on [code].
  final Color codeKeyword;

  /// Failures on [code].
  final Color codeError;

  /// The colors of the theme around [context], or the light ones without it.
  static ExampleColors of(BuildContext context) =>
      Theme.of(context).extension<ExampleColors>() ?? light;

  /// For the light theme.
  static const ExampleColors light = ExampleColors(
    fresh: Color(0xFFFFD65A),
    onFresh: Color(0xFF2B2200),
    code: Color(0xFF12302A),
    onCode: Color(0xFFDCEBE6),
    codeComment: Color(0xFF93B0A8),
    codeString: Color(0xFF9FE0B8),
    codeKeyword: Color(0xFFFFD98A),
    codeError: Color(0xFFFFB0A3),
  );

  /// For the dark theme.
  static const ExampleColors dark = ExampleColors(
    fresh: Color(0xFFE3B93C),
    onFresh: Color(0xFF241C00),
    code: Color(0xFF0A1C18),
    onCode: Color(0xFFD3E4DE),
    codeComment: Color(0xFF86A39B),
    codeString: Color(0xFF93D6AD),
    codeKeyword: Color(0xFFF2CB7A),
    codeError: Color(0xFFFFB0A3),
  );

  @override
  ExampleColors copyWith() => this;

  @override
  ExampleColors lerp(ExampleColors? other, double t) =>
      other == null || t < 0.5 ? this : other;
}

const ColorScheme _light = ColorScheme(
  brightness: Brightness.light,
  primary: Color(0xFF0B5D4E),
  onPrimary: Color(0xFFFFFFFF),
  primaryContainer: Color(0xFFCBE7DF),
  onPrimaryContainer: Color(0xFF06382F),
  secondary: Color(0xFF3F5D56),
  onSecondary: Color(0xFFFFFFFF),
  secondaryContainer: Color(0xFFDDEAE6),
  onSecondaryContainer: Color(0xFF163730),
  tertiary: Color(0xFF7A5B00),
  onTertiary: Color(0xFFFFFFFF),
  error: Color(0xFFB3301E),
  onError: Color(0xFFFFFFFF),
  errorContainer: Color(0xFFFCE0DB),
  onErrorContainer: Color(0xFF5E150A),
  surface: Color(0xFFEFF4F2),
  onSurface: Color(0xFF10231F),
  onSurfaceVariant: Color(0xFF4B625C),
  surfaceContainerLowest: Color(0xFFFFFFFF),
  surfaceContainerLow: Color(0xFFFFFFFF),
  surfaceContainer: Color(0xFFE6EDEA),
  surfaceContainerHigh: Color(0xFFDEE8E4),
  surfaceContainerHighest: Color(0xFFD5E1DD),
  outline: Color(0xFF6F8781),
  outlineVariant: Color(0xFFCBD8D4),
);

const ColorScheme _dark = ColorScheme(
  brightness: Brightness.dark,
  primary: Color(0xFF86D9C3),
  onPrimary: Color(0xFF04372D),
  primaryContainer: Color(0xFF1D5447),
  onPrimaryContainer: Color(0xFFD0F1E7),
  secondary: Color(0xFFA9C7BF),
  onSecondary: Color(0xFF12312A),
  secondaryContainer: Color(0xFF26423B),
  onSecondaryContainer: Color(0xFFD3E8E1),
  tertiary: Color(0xFFE8C767),
  onTertiary: Color(0xFF3B2C00),
  error: Color(0xFFFFB0A3),
  onError: Color(0xFF5E150A),
  errorContainer: Color(0xFF6E2417),
  onErrorContainer: Color(0xFFFFDDD7),
  surface: Color(0xFF11211D),
  onSurface: Color(0xFFE0EBE7),
  onSurfaceVariant: Color(0xFFA6BCB5),
  surfaceContainerLowest: Color(0xFF0C1916),
  surfaceContainerLow: Color(0xFF192C27),
  surfaceContainer: Color(0xFF1D322C),
  surfaceContainerHigh: Color(0xFF243B34),
  surfaceContainerHighest: Color(0xFF2D463F),
  outline: Color(0xFF7F9890),
  outlineVariant: Color(0xFF33493F),
);

/// The example's light or dark theme.
ThemeData exampleTheme(Brightness brightness) {
  final bool dark = brightness == Brightness.dark;
  final ColorScheme scheme = dark ? _dark : _light;
  final ThemeData base = ThemeData(useMaterial3: true, colorScheme: scheme);
  final TextTheme text = base.textTheme;
  const RoundedRectangleBorder control = RoundedRectangleBorder(
    borderRadius: BorderRadius.all(Radius.circular(8)),
  );
  const Size controlSize = Size(48, 44);
  OutlineInputBorder field(Color color, [double width = 1]) =>
      OutlineInputBorder(
        borderRadius: const BorderRadius.all(Radius.circular(8)),
        borderSide: BorderSide(color: color, width: width),
      );
  return base.copyWith(
    scaffoldBackgroundColor: scheme.surface,
    textTheme: text.copyWith(
      headlineMedium: text.headlineMedium?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -0.6,
        height: 1.15,
      ),
      titleLarge: text.titleLarge?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -0.3,
      ),
      titleMedium: text.titleMedium?.copyWith(
        fontWeight: FontWeight.w600,
        letterSpacing: 0,
      ),
      bodyLarge: text.bodyLarge?.copyWith(letterSpacing: 0, height: 1.45),
      bodyMedium: text.bodyMedium?.copyWith(letterSpacing: 0, height: 1.45),
      bodySmall: text.bodySmall?.copyWith(
        letterSpacing: 0,
        color: scheme.onSurfaceVariant,
      ),
    ),
    appBarTheme: AppBarTheme(
      centerTitle: false,
      backgroundColor: scheme.surface,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
      titleTextStyle: text.titleLarge?.copyWith(
        fontSize: 20,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.3,
        color: scheme.onSurface,
      ),
      systemOverlayStyle: dark
          ? SystemUiOverlayStyle.light
          : SystemUiOverlayStyle.dark,
    ),
    cardTheme: CardThemeData(
      elevation: 0,
      margin: EdgeInsets.zero,
      color: scheme.surfaceContainerLow,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(12)),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(shape: control, minimumSize: controlSize),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        shape: control,
        minimumSize: controlSize,
        side: BorderSide(color: scheme.outline),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(shape: control),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: SegmentedButton.styleFrom(
        shape: control,
        minimumSize: controlSize,
      ),
    ),
    chipTheme: ChipThemeData(
      shape: control,
      side: BorderSide(color: scheme.outlineVariant),
      backgroundColor: scheme.surfaceContainerLow,
      selectedColor: scheme.primaryContainer,
      checkmarkColor: scheme.onPrimaryContainer,
      labelStyle: text.labelLarge?.copyWith(color: scheme.onSurface),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: scheme.surfaceContainerLow,
      border: field(scheme.outlineVariant),
      enabledBorder: field(scheme.outlineVariant),
      focusedBorder: field(scheme.primary, 2),
    ),
    snackBarTheme: const SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: control,
    ),
    dividerTheme: DividerThemeData(color: scheme.outlineVariant, space: 1),
    extensions: <ThemeExtension<dynamic>>[
      if (dark) ExampleColors.dark else ExampleColors.light,
    ],
  );
}
