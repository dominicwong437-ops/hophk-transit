import 'package:material_ui/material_ui.dart';

/// Hong Kong transit color palette and Material 3 theme for HopHK Transit.
class HopHkTheme {
  HopHkTheme._();

  static const Color primaryInk = Color(0xFF0F2D46);
  static const Color accentTeal = Color(0xFF00796B);
  static const Color surfaceBg = Color(0xFFF5F7FA);
  static const Color cardBorder = Color(0xFFE2E8F0);

  static ThemeData lightTheme() {
    final scheme = ColorScheme.fromSeed(
      seedColor: primaryInk,
      brightness: Brightness.light,
      surface: surfaceBg,
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: surfaceBg,
      appBarTheme: const AppBarTheme(
        backgroundColor: primaryInk,
        foregroundColor: Colors.white,
        elevation: 0,
        centerTitle: false,
      ),
      cardTheme: CardThemeData(
        color: Colors.white,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: const BorderSide(color: cardBorder),
        ),
        margin: EdgeInsets.zero,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: Colors.white,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: cardBorder),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: cardBorder),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: primaryInk, width: 1.5),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 12,
        ),
      ),
    );
  }

  /// High-contrast theme used in T23 Elderly / Large-Text Mode (larger tap targets, stronger borders).
  static ThemeData highContrastLightTheme() {
    const hcScheme = ColorScheme.light(
      primary: Color(0xFF071B2E),
      onPrimary: Colors.white,
      secondary: Color(0xFF005248),
      onSecondary: Colors.white,
      surface: Colors.white,
      onSurface: Color(0xFF0B1220),
      error: Color(0xFF8C0D0D),
      onError: Colors.white,
      outline: Color(0xFF334155),
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: hcScheme,
      scaffoldBackgroundColor: const Color(0xFFF1F5F9),
      visualDensity: VisualDensity.standard,
      materialTapTargetSize: MaterialTapTargetSize.padded,
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xFF071B2E),
        foregroundColor: Colors.white,
        elevation: 0,
        centerTitle: false,
      ),
      cardTheme: CardThemeData(
        color: Colors.white,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: const BorderSide(color: Color(0xFF475569), width: 1.5),
        ),
        margin: EdgeInsets.zero,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(48, 52),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          minimumSize: const Size(48, 48),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: Colors.white,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: Color(0xFF334155), width: 1.5),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: Color(0xFF334155), width: 1.5),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: Color(0xFF071B2E), width: 2.2),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 14,
        ),
      ),
    );
  }

  /// True when effective text scaling is in Elderly / Large-Text range (>= ~1.3x).
  static bool isLargeText(BuildContext context) {
    return MediaQuery.textScalerOf(context).scale(14) >= 18.0;
  }

  static Color operatorColor(String op) {
    switch (op.toUpperCase()) {
      case 'KMB':
      case 'KMB+CTB':
        return const Color(0xFFC62828);
      case 'LWB':
      case 'LWB+CTB':
        return const Color(0xFFE65100);
      case 'CTB':
        return const Color(0xFFF59E0B);
      case 'NLB':
        return const Color(0xFF0284C7);
      case 'GMB':
        return const Color(0xFF15803D);
      case 'MTR':
        return const Color(0xFFA6192E);
      case 'AEL':
        return const Color(0xFF007078);
      case 'LRT':
        return const Color(0xFFB45309);
      case 'MTR_BUS':
      case 'LRTFEEDER':
        return const Color(0xFF4F46E5);
      case 'TRAM':
        return const Color(0xFF047857);
      case 'FERRY':
        return const Color(0xFF0369A1);
      default:
        return const Color(0xFF475569);
    }
  }

  static Color operatorForeground(String op) {
    return op.toUpperCase() == 'CTB' ? const Color(0xFF1E293B) : Colors.white;
  }
}
