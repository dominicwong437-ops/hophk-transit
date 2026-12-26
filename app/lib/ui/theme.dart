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
