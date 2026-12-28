import 'package:material_ui/material_ui.dart';

/// 4-state service status indicator semantics locked by Doll.
///
/// Visual dot/icon ONLY — never print redundant status words such as
/// 「服務正常」「服務中」「延誤或部分受阻」「暫停服務或嚴重受阻」「不在服務時間」.
enum ServiceStatusTone {
  /// Green dot: in service / normal.
  normal,

  /// Amber dot / warning icon: delay, partial disruption, or last-bus warning.
  amber,

  /// Red alert icon: suspended / severe disruption.
  red,

  /// Grey dot: out of service hours.
  grey,
}

/// Accessible / tooltip Traditional Chinese label for a [ServiceStatusTone].
///
/// Used ONLY for screen-reader [Semantics] and tap [Tooltip] — never rendered
/// inline next to the dot/icon.
String serviceStatusLabelZh(ServiceStatusTone tone) {
  switch (tone) {
    case ServiceStatusTone.normal:
      return '正常服務';
    case ServiceStatusTone.amber:
      return '延誤或部分受阻';
    case ServiceStatusTone.red:
      return '暫停服務或嚴重受阻';
    case ServiceStatusTone.grey:
      return '非服務時間';
  }
}

/// Compact 4-state status dot/icon with zero visible status prose.
///
/// Exposes exact accessible label via [Semantics] and on-tap [Tooltip].
class ServiceStatusIndicator extends StatelessWidget {
  const ServiceStatusIndicator({
    super.key,
    required this.tone,
    this.dotSize = 8,
    this.iconSize = 14,
  });

  final ServiceStatusTone tone;
  final double dotSize;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final isDot =
        tone == ServiceStatusTone.normal || tone == ServiceStatusTone.grey;
    final label = serviceStatusLabelZh(tone);
    return Semantics(
      label: label,
      child: Tooltip(
        message: label,
        triggerMode: TooltipTriggerMode.tap,
        excludeFromSemantics: true,
        child: Icon(
          HopHkTheme.serviceStatusIcon(tone),
          size: isDot ? dotSize : iconSize,
          color: HopHkTheme.serviceStatusColor(tone),
        ),
      ),
    );
  }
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

/// Shared UI-0 semantic color tokens registered on both light and dark themes.
///
/// Every foreground/background pair is verified WCAG 2.1 AA (`>= 4.5:1`).
class HopHkColors extends ThemeExtension<HopHkColors> {
  const HopHkColors({
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.surfaceBg,
    required this.cardSurface,
    required this.cardBorder,
    required this.accentTeal,
    required this.selectedFg,
    required this.selectedBg,
    required this.etaLiveFg,
    required this.etaLiveBg,
    required this.etaSchedFg,
    required this.etaSchedBg,
    required this.etaStaleFg,
    required this.etaStaleBg,
    required this.dangerFg,
    required this.dangerBg,
  });

  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color surfaceBg;
  final Color cardSurface;
  final Color cardBorder;
  final Color accentTeal;
  final Color selectedFg;
  final Color selectedBg;
  final Color etaLiveFg;
  final Color etaLiveBg;
  final Color etaSchedFg;
  final Color etaSchedBg;
  final Color etaStaleFg;
  final Color etaStaleBg;
  final Color dangerFg;
  final Color dangerBg;

  static const HopHkColors light = HopHkColors(
    textPrimary: Color(0xFF0F172A),
    textSecondary: Color(0xFF475569),
    textMuted: Color(0xFF64748B),
    surfaceBg: Color(0xFFF5F7FA),
    cardSurface: Color(0xFFFFFFFF),
    cardBorder: Color(0xFFE2E8F0),
    accentTeal: Color(0xFF00796B),
    selectedFg: Color(0xFFFFFFFF),
    selectedBg: Color(0xFF00796B),
    etaLiveFg: Color(0xFF047857),
    etaLiveBg: Color(0xFFECFDF5),
    etaSchedFg: Color(0xFF92400E),
    etaSchedBg: Color(0xFFFFFBEB),
    etaStaleFg: Color(0xFF475569),
    etaStaleBg: Color(0xFFF1F5F9),
    dangerFg: Color(0xFF991B1B),
    dangerBg: Color(0xFFFEF2F2),
  );

  static const HopHkColors dark = HopHkColors(
    textPrimary: Color(0xFFF1F5F9),
    textSecondary: Color(0xFFCBD5E1),
    textMuted: Color(0xFF94A3B8),
    surfaceBg: Color(0xFF0B1220),
    cardSurface: Color(0xFF162032),
    cardBorder: Color(0xFF263449),
    accentTeal: Color(0xFF2DD4BF),
    selectedFg: Color(0xFF042F2E),
    selectedBg: Color(0xFF2DD4BF),
    etaLiveFg: Color(0xFF34D399),
    etaLiveBg: Color(0xFF064E3B),
    etaSchedFg: Color(0xFFFCD34D),
    etaSchedBg: Color(0xFF451A03),
    etaStaleFg: Color(0xFFCBD5E1),
    etaStaleBg: Color(0xFF1E293B),
    dangerFg: Color(0xFFFCA5A5),
    dangerBg: Color(0xFF450A0A),
  );

  static HopHkColors of(BuildContext context) {
    final ext = Theme.of(context).extension<HopHkColors>();
    if (ext != null) return ext;
    return Theme.of(context).brightness == Brightness.dark ? dark : light;
  }

  @override
  HopHkColors copyWith({
    Color? textPrimary,
    Color? textSecondary,
    Color? textMuted,
    Color? surfaceBg,
    Color? cardSurface,
    Color? cardBorder,
    Color? accentTeal,
    Color? selectedFg,
    Color? selectedBg,
    Color? etaLiveFg,
    Color? etaLiveBg,
    Color? etaSchedFg,
    Color? etaSchedBg,
    Color? etaStaleFg,
    Color? etaStaleBg,
    Color? dangerFg,
    Color? dangerBg,
  }) {
    return HopHkColors(
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textMuted: textMuted ?? this.textMuted,
      surfaceBg: surfaceBg ?? this.surfaceBg,
      cardSurface: cardSurface ?? this.cardSurface,
      cardBorder: cardBorder ?? this.cardBorder,
      accentTeal: accentTeal ?? this.accentTeal,
      selectedFg: selectedFg ?? this.selectedFg,
      selectedBg: selectedBg ?? this.selectedBg,
      etaLiveFg: etaLiveFg ?? this.etaLiveFg,
      etaLiveBg: etaLiveBg ?? this.etaLiveBg,
      etaSchedFg: etaSchedFg ?? this.etaSchedFg,
      etaSchedBg: etaSchedBg ?? this.etaSchedBg,
      etaStaleFg: etaStaleFg ?? this.etaStaleFg,
      etaStaleBg: etaStaleBg ?? this.etaStaleBg,
      dangerFg: dangerFg ?? this.dangerFg,
      dangerBg: dangerBg ?? this.dangerBg,
    );
  }

  @override
  HopHkColors lerp(ThemeExtension<HopHkColors>? other, double t) {
    if (other is! HopHkColors) return this;
    return HopHkColors(
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      textMuted: Color.lerp(textMuted, other.textMuted, t)!,
      surfaceBg: Color.lerp(surfaceBg, other.surfaceBg, t)!,
      cardSurface: Color.lerp(cardSurface, other.cardSurface, t)!,
      cardBorder: Color.lerp(cardBorder, other.cardBorder, t)!,
      accentTeal: Color.lerp(accentTeal, other.accentTeal, t)!,
      selectedFg: Color.lerp(selectedFg, other.selectedFg, t)!,
      selectedBg: Color.lerp(selectedBg, other.selectedBg, t)!,
      etaLiveFg: Color.lerp(etaLiveFg, other.etaLiveFg, t)!,
      etaLiveBg: Color.lerp(etaLiveBg, other.etaLiveBg, t)!,
      etaSchedFg: Color.lerp(etaSchedFg, other.etaSchedFg, t)!,
      etaSchedBg: Color.lerp(etaSchedBg, other.etaSchedBg, t)!,
      etaStaleFg: Color.lerp(etaStaleFg, other.etaStaleFg, t)!,
      etaStaleBg: Color.lerp(etaStaleBg, other.etaStaleBg, t)!,
      dangerFg: Color.lerp(dangerFg, other.dangerFg, t)!,
      dangerBg: Color.lerp(dangerBg, other.dangerBg, t)!,
    );
  }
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
  static const Color glassActivePill = Color(0x337DD3FC);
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

  // 4-state service status indicator colors.
  static const Color statusNormal = Color(0xFF15803D); // green dot
  static const Color statusAmber = Color(0xFFB45309); // amber dot / warning
  static const Color statusRed = Color(0xFFB91C1C); // red alert
  static const Color statusGrey = Color(0xFF64748B); // grey dot (out of service)

  static Color serviceStatusColor(ServiceStatusTone tone) {
    switch (tone) {
      case ServiceStatusTone.normal:
        return statusNormal;
      case ServiceStatusTone.amber:
        return statusAmber;
      case ServiceStatusTone.red:
        return statusRed;
      case ServiceStatusTone.grey:
        return statusGrey;
    }
  }

  static IconData serviceStatusIcon(ServiceStatusTone tone) {
    switch (tone) {
      case ServiceStatusTone.normal:
      case ServiceStatusTone.grey:
        return Icons.circle;
      case ServiceStatusTone.amber:
        return Icons.warning_amber_rounded;
      case ServiceStatusTone.red:
        return Icons.error_outline_rounded;
    }
  }

  static EtaChipColors etaChipColors(
    EtaTrustStyle style, {
    Brightness brightness = Brightness.light,
  }) {
    final palette =
        brightness == Brightness.dark ? HopHkColors.dark : HopHkColors.light;
    switch (style) {
      case EtaTrustStyle.live:
        return EtaChipColors(
          background: palette.etaLiveBg,
          foreground: palette.etaLiveFg,
        );
      case EtaTrustStyle.scheduled:
        return EtaChipColors(
          background: palette.etaSchedBg,
          foreground: palette.etaSchedFg,
        );
      case EtaTrustStyle.stale:
      case EtaTrustStyle.offline:
        return EtaChipColors(
          background: palette.etaStaleBg,
          foreground: palette.etaStaleFg,
        );
    }
  }

  /// Context-aware ETA chip colors derived from [HopHkColors.of].
  static EtaChipColors etaChipColorsOf(
    BuildContext context,
    EtaTrustStyle style,
  ) {
    final palette = HopHkColors.of(context);
    switch (style) {
      case EtaTrustStyle.live:
        return EtaChipColors(
          background: palette.etaLiveBg,
          foreground: palette.etaLiveFg,
        );
      case EtaTrustStyle.scheduled:
        return EtaChipColors(
          background: palette.etaSchedBg,
          foreground: palette.etaSchedFg,
        );
      case EtaTrustStyle.stale:
      case EtaTrustStyle.offline:
        return EtaChipColors(
          background: palette.etaStaleBg,
          foreground: palette.etaStaleFg,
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
      extensions: const <ThemeExtension<dynamic>>[HopHkColors.light],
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

  /// Full readable dark theme backed by [HopHkDarkTokens] (UI Stage 4).
  static ThemeData darkTheme() {
    const scheme = ColorScheme.dark(
      primary: HopHkDarkTokens.primaryInk,
      onPrimary: Color(0xFF071B2E),
      secondary: HopHkDarkTokens.accentTeal,
      onSecondary: Color(0xFF042F2E),
      surface: HopHkDarkTokens.cardSurface,
      onSurface: HopHkDarkTokens.textPrimary,
      outline: HopHkDarkTokens.cardBorder,
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: HopHkDarkTokens.surfaceBg,
      extensions: const <ThemeExtension<dynamic>>[HopHkColors.dark],
      appBarTheme: const AppBarTheme(
        backgroundColor: HopHkDarkTokens.cardSurface,
        foregroundColor: HopHkDarkTokens.textPrimary,
        elevation: 0,
        centerTitle: false,
      ),
      cardTheme: CardThemeData(
        color: HopHkDarkTokens.cardSurface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusCard),
          side: const BorderSide(color: HopHkDarkTokens.cardBorder),
        ),
        margin: EdgeInsets.zero,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: HopHkDarkTokens.cardSurface,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusCard),
          borderSide: const BorderSide(color: HopHkDarkTokens.cardBorder),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusCard),
          borderSide: const BorderSide(color: HopHkDarkTokens.cardBorder),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusCard),
          borderSide: const BorderSide(
            color: HopHkDarkTokens.primaryInk,
            width: 1.5,
          ),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 12,
        ),
      ),
    );
  }

  /// Backward-compatible alias for [darkTheme].
  static ThemeData darkThemeStub() => darkTheme();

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
