import 'package:material_ui/material_ui.dart';

/// Service status indicator semantics locked by Doll for UI Redesign.
enum ServiceStatusTone {
  /// Green dot: normal service.
  normal,

  /// Amber dot / warning icon: delay or minor disruption.
  delay,

  /// Red alert icon: suspended or severe disruption.
  disrupted,
}

/// Visual trust style for ETA chips (WCAG AA contrast >= 4.5:1).
enum EtaTrustStyle {
  live,
  scheduled,
  stale,
  offline,
}

class EtaChipColors {
  const EtaChipColors({required this.background, required this.foreground});
  final Color background;
  final Color foreground;
}

/// Dark mode token stubs reserved for a later UI pass (light + high-contrast ship first).
class HopHkDarkTokens {
  HopHkDarkTokens._();

  static const Color primaryInk = Color(0xFF7DD3FC);
  static const Color accentTeal = Color(0xFF2DD4BF);
  static const Color surfaceBg = Color(0xFF0B1220);
  static const Color cardSurface = Color(0xFF162032);
  static const Color cardBorder = Color(0xFF263449);
  static const Color textPrimary = Color(0xFFF1F5F9);
  static const Color textSecondary = Color(0xFFCBD5E1);
  static const Color glassFill = Color(0xB8162032);
  static const Color glassBorder = Color(0x3DFFFFFF);
}

/// Hong Kong transit design system tokens and Material 3 theme for HopHK Transit.
class HopHkTheme {
  HopHkTheme._();

  // Core light tokens.
  static const Color primaryInk = Color(0xFF0F2D46);
  static const Color accentTeal = Color(0xFF00796B);
  static const Color surfaceBg = Color(0xFFF5F7FA);
  static const Color cardSurface = Color(0xFFFFFFFF);
  static const Color cardBorder = Color(0xFFE2E8F0);
  static const Color textPrimary = Color(0xFF0F172A);
  static const Color textSecondary = Color(0xFF475569);

  // Spacing & radius tokens.
  static const double space4 = 4;
  static const double space8 = 8;
  static const double space12 = 12;
  static const double space16 = 16;
  static const double space20 = 20;
  static const double space24 = 24;
  static const double radiusCard = 12;
  static const double radiusBadge = 10;
  static const double radiusChip = 8;
  static const double radiusSheet = 20;

  // iOS 27 Liquid Glass tokens.
  static const double glassBlurSigma = 22.0;
  static const Color glassLightFill = Color(0xBFFFFFFF); // ~75% frosted white
  static const Color glassLightBorder = Color(0xCCFFFFFF); // crisp specular rim
  static const Color glassLightActivePill = Color(0x1F0F2D46); // soft ink tint
  static const Color glassShadow = Color(0x1F0F172A);

  // Service status indicator colors.
  static const Color statusNormal = Color(0xFF15803D); // green dot
  static const Color statusDelay = Color(0xFFB45309); // amber dot / warning
  static const Color statusDisrupted = Color(0xFFB91C1C); // red alert

  static Color serviceStatusColor(ServiceStatusTone tone) {
    switch (tone) {
      case ServiceStatusTone.normal:
        return statusNormal;
      case ServiceStatusTone.delay:
        return statusDelay;
      case ServiceStatusTone.disrupted:
        return statusDisrupted;
    }
  }

  static IconData serviceStatusIcon(ServiceStatusTone tone) {
    switch (tone) {
      case ServiceStatusTone.normal:
        return Icons.circle;
      case ServiceStatusTone.delay:
        return Icons.warning_amber_rounded;
      case ServiceStatusTone.disrupted:
        return Icons.error_outline_rounded;
    }
  }

  static EtaChipColors etaChipColors(EtaTrustStyle style) {
    switch (style) {
      case EtaTrustStyle.live:
        return const EtaChipColors(
          background: Color(0xFFE6F4EA),
          foreground: Color(0xFF137333),
        );
      case EtaTrustStyle.scheduled:
        return const EtaChipColors(
          background: Color(0xFFEFF6FF),
          foreground: Color(0xFF1E40AF),
        );
      case EtaTrustStyle.stale:
        return const EtaChipColors(
          background: Color(0xFFF1F5F9),
          foreground: Color(0xFF475569),
        );
      case EtaTrustStyle.offline:
        return const EtaChipColors(
          background: Color(0xFFF8FAFC),
          foreground: Color(0xFF64748B),
        );
    }
  }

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
        color: cardSurface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusCard),
          side: const BorderSide(color: cardBorder),
        ),
        margin: EdgeInsets.zero,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: cardSurface,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusCard),
          borderSide: const BorderSide(color: cardBorder),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusCard),
          borderSide: const BorderSide(color: cardBorder),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusCard),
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
          borderRadius: BorderRadius.circular(radiusCard),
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
          borderRadius: BorderRadius.circular(radiusCard),
          borderSide: const BorderSide(color: Color(0xFF334155), width: 1.5),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusCard),
          borderSide: const BorderSide(color: Color(0xFF334155), width: 1.5),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusCard),
          borderSide: const BorderSide(color: Color(0xFF071B2E), width: 2.2),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 14,
        ),
      ),
    );
  }

  /// Dark theme stub returning a coherent dark palette for future activation.
  static ThemeData darkThemeStub() {
    final scheme = ColorScheme.fromSeed(
      seedColor: HopHkDarkTokens.primaryInk,
      brightness: Brightness.dark,
      surface: HopHkDarkTokens.surfaceBg,
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: HopHkDarkTokens.surfaceBg,
    );
  }

  /// True when effective text scaling is in Elderly / Large-Text range (>= ~1.3x).
  static bool isLargeText(BuildContext context) {
    return MediaQuery.textScalerOf(context).scale(14) >= 18.0;
  }

  /// Official Hong Kong transit operator colors.
  static Color operatorColor(String op) {
    switch (op.toUpperCase()) {
      case 'KMB':
      case 'KMB+CTB':
        return const Color(0xFFC62828); // KMB red
      case 'LWB':
      case 'LWB+CTB':
        return const Color(0xFFE65100); // LWB orange
      case 'CTB':
        return const Color(0xFFF59E0B); // CTB yellow (pair w/ dark ink)
      case 'NLB':
        return const Color(0xFF0284C7); // NLB blue
      case 'GMB':
        return const Color(0xFF15803D); // GMB green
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

  /// Secondary accent for Citybus yellow/blue styling.
  static const Color ctbBlue = Color(0xFF005AA0);

  /// Official MTR line colors (10 lines).
  static Color mtrLineColor(String lineCode) {
    switch (lineCode.toUpperCase()) {
      case 'ISL':
        return const Color(0xFF0860A8); // Island Line
      case 'TWL':
        return const Color(0xFFD71920); // Tsuen Wan Line
      case 'KTL':
        return const Color(0xFF00AB4E); // Kwun Tong Line
      case 'EAL':
        return const Color(0xFF53B7E8); // East Rail Line
      case 'TML':
        return const Color(0xFF923011); // Tuen Ma Line
      case 'TKL':
        return const Color(0xFF7D499D); // Tseung Kwan O Line
      case 'TCL':
        return const Color(0xFFF7943E); // Tung Chung Line
      case 'AEL':
        return const Color(0xFF00888A); // Airport Express
      case 'SIL':
        return const Color(0xFFBAC429); // South Island Line
      case 'DRL':
        return const Color(0xFFF173AC); // Disneyland Resort Line
      default:
        return operatorColor('MTR');
    }
  }

  static Color operatorForeground(String op) {
    return op.toUpperCase() == 'CTB' ? const Color(0xFF1E293B) : Colors.white;
  }

  static Color mtrLineForeground(String lineCode) {
    switch (lineCode.toUpperCase()) {
      case 'SIL':
      case 'EAL':
      case 'TCL':
        return const Color(0xFF0F172A);
      default:
        return Colors.white;
    }
  }
}
