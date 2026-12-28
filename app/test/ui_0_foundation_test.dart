import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/ui/route_service_status.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/ui_state_views.dart';
import 'package:material_ui/material_ui.dart';

/// Computes WCAG 2.1 relative luminance for an opaque sRGB [Color].
double _relativeLuminance(Color color) {
  double linearize(double c) =>
      c <= 0.03928 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

  final r = linearize(color.r);
  final g = linearize(color.g);
  final b = linearize(color.b);
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

/// Computes WCAG 2.1 contrast ratio between [fg] and [bg].
double _contrastRatio(Color fg, Color bg) {
  final l1 = _relativeLuminance(fg);
  final l2 = _relativeLuminance(bg);
  final lighter = math.max(l1, l2);
  final darker = math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  group('UI-0 — HopHkColors WCAG 2.1 AA Tokens', () {
    test('registers HopHkColors on both light and dark themes', () {
      final lightExt = HopHkTheme.lightTheme().extension<HopHkColors>();
      final darkExt = HopHkTheme.darkTheme().extension<HopHkColors>();
      expect(lightExt, isNotNull);
      expect(darkExt, isNotNull);
      expect(lightExt, equals(HopHkColors.light));
      expect(darkExt, equals(HopHkColors.dark));
    });

    test('every fg/bg pair in Section 2 meets WCAG 2.1 AA (>= 4.5:1) in light and dark', () {
      final themes = <String, HopHkColors>{
        'light': HopHkColors.light,
        'dark': HopHkColors.dark,
      };

      for (final entry in themes.entries) {
        final mode = entry.key;
        final c = entry.value;
        final pairs = <(String, Color, Color)>[
          ('textPrimary / cardSurface', c.textPrimary, c.cardSurface),
          ('textSecondary / cardSurface', c.textSecondary, c.cardSurface),
          ('textMuted / cardSurface', c.textMuted, c.cardSurface),
          ('textPrimary / surfaceBg', c.textPrimary, c.surfaceBg),
          ('accentTeal / cardSurface', c.accentTeal, c.cardSurface),
          ('selectedFg / selectedBg', c.selectedFg, c.selectedBg),
          ('etaLiveFg / etaLiveBg', c.etaLiveFg, c.etaLiveBg),
          ('etaSchedFg / etaSchedBg', c.etaSchedFg, c.etaSchedBg),
          ('etaStaleFg / etaStaleBg', c.etaStaleFg, c.etaStaleBg),
          ('dangerFg / dangerBg', c.dangerFg, c.dangerBg),
        ];

        for (final (name, fg, bg) in pairs) {
          final ratio = _contrastRatio(fg, bg);
          expect(
            ratio,
            greaterThanOrEqualTo(4.5),
            reason: '$mode $name contrast ratio ${ratio.toStringAsFixed(2)}:1 < 4.5:1',
          );
        }
      }
    });

    testWidgets('etaChipColors and etaChipColorsOf are brightness-aware', (tester) async {
      for (final style in EtaTrustStyle.values) {
        final light = HopHkTheme.etaChipColors(style, brightness: Brightness.light);
        final dark = HopHkTheme.etaChipColors(style, brightness: Brightness.dark);
        expect(_contrastRatio(light.foreground, light.background), greaterThanOrEqualTo(4.5));
        expect(_contrastRatio(dark.foreground, dark.background), greaterThanOrEqualTo(4.5));
        expect(dark.background, isNot(equals(light.background)));
      }

      late EtaChipColors darkLiveFromCtx;
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.darkTheme(),
          home: Builder(
            builder: (context) {
              darkLiveFromCtx = HopHkTheme.etaChipColorsOf(context, EtaTrustStyle.live);
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(darkLiveFromCtx.background, HopHkColors.dark.etaLiveBg);
      expect(darkLiveFromCtx.foreground, HopHkColors.dark.etaLiveFg);
    });
  });

  group('UI-0 — ServiceStatusIndicator Accessibility', () {
    final expectedLabels = <ServiceStatusTone, String>{
      ServiceStatusTone.normal: '正常服務',
      ServiceStatusTone.amber: '延誤或部分受阻',
      ServiceStatusTone.red: '暫停服務或嚴重受阻',
      ServiceStatusTone.grey: '非服務時間',
    };

    for (final entry in expectedLabels.entries) {
      testWidgets('tone ${entry.key.name} renders zero Text, exact Semantics label, and tap Tooltip', (tester) async {
        final handle = tester.ensureSemantics();
        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: HopHkTheme.lightTheme(),
              home: Scaffold(
                body: Center(
                  child: ServiceStatusIndicator(tone: entry.key),
                ),
              ),
            ),
          );

          // Visually dot/icon only — zero visible Text widgets.
          expect(find.byType(Text), findsNothing);

          // Semantics label exposed accurately.
          expect(serviceStatusLabelZh(entry.key), entry.value);
          expect(find.bySemanticsLabel(entry.value), findsOneWidget);

          // Tooltip configured with exact message and tap trigger mode.
          final tooltip = tester.widget<Tooltip>(find.byType(Tooltip));
          expect(tooltip.message, entry.value);
          expect(tooltip.triggerMode, TooltipTriggerMode.tap);

          // Tapping opens tooltip with expected message.
          await tester.tap(find.byType(ServiceStatusIndicator));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(find.text(entry.value), findsOneWidget);
        } finally {
          handle.dispose();
        }
      });
    }
  });

  group('UI-0 — Shared Three-State Views (Light & Dark)', () {
    for (final entry in <String, ThemeData>{
      'light': HopHkTheme.lightTheme(),
      'dark': HopHkTheme.darkTheme(),
    }.entries) {
      testWidgets('renders all 4 state widgets cleanly in ${entry.key} mode', (tester) async {
        var retried = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: entry.value,
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    const HopHkLoadingView(),
                    const HopHkEmptyView(
                      icon: Icons.search_off_rounded,
                      title: '沒有符合的路線',
                      subtitle: '請嘗試其他關鍵字',
                    ),
                    HopHkErrorView(
                      message: '暫時未能載入資料',
                      onRetry: () => retried = true,
                    ),
                    const HopHkUnverifiedDataNotice(),
                  ],
                ),
              ),
            ),
          ),
        );

        expect(find.text('載入中…'), findsOneWidget);
        expect(find.text('沒有符合的路線'), findsOneWidget);
        expect(find.text('請嘗試其他關鍵字'), findsOneWidget);
        expect(find.text('暫時未能載入資料'), findsOneWidget);
        expect(find.text('重試'), findsOneWidget);
        expect(find.text('暫未有已核實資料'), findsOneWidget);

        await tester.tap(find.text('重試'));
        await tester.pump();
        expect(retried, isTrue);
      });
    }
  });

  group('UI-0 — Scenario 3 Last-Bus Definition', () {
    final firstLast = const [
      FirstLastInfo(
        dayType: 'WEEKDAY',
        firstTime: '06:00',
        lastTime: '23:55',
      ),
    ];
    final freqs = const [
      FrequencyInfo(
        serviceId: 'WEEKDAY',
        startTime: '06:00',
        endTime: '23:59',
        headwaySec: 600,
      ),
    ];
    final refTime = DateTime(2026, 12, 28, 23, 30); // Monday

    int maxOf(List<int> counts) => counts.reduce(math.max);

    test('Positive: planRoute + boarding == 1 + preceding == [0, 1] -> amber, isLastBus: true', () {
      final result = computeRouteServiceStatus(
        routeUid: 'KMB:1A:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: refTime,
        firstLastRows: firstLast,
        frequencies: freqs,
        boardingStopEtaCount: 1,
        precedingStopsMaxEtaCount: maxOf([0, 1]),
      );
      expect(result.tone, ServiceStatusTone.amber);
      expect(result.isLastBus, isTrue);
    });

    test('Negative A: boarding == 1 + preceding == [1, 2] -> normal, isLastBus: false', () {
      final result = computeRouteServiceStatus(
        routeUid: 'KMB:1A:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: refTime,
        firstLastRows: firstLast,
        frequencies: freqs,
        boardingStopEtaCount: 1,
        precedingStopsMaxEtaCount: maxOf([1, 2]),
      );
      expect(result.tone, ServiceStatusTone.normal);
      expect(result.isLastBus, isFalse);
    });

    test('Negative B: boarding == 2 + preceding == [1, 1] -> normal, isLastBus: false', () {
      final result = computeRouteServiceStatus(
        routeUid: 'KMB:1A:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: refTime,
        firstLastRows: firstLast,
        frequencies: freqs,
        boardingStopEtaCount: 2,
        precedingStopsMaxEtaCount: maxOf([1, 1]),
      );
      expect(result.tone, ServiceStatusTone.normal);
      expect(result.isLastBus, isFalse);
    });

    test('Negative C: browse/searchRoute + boarding == 1 + preceding == [0] -> isLastBus: false', () {
      final result = computeRouteServiceStatus(
        routeUid: 'KMB:1A:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: refTime,
        firstLastRows: firstLast,
        frequencies: freqs,
        boardingStopEtaCount: 1,
        precedingStopsMaxEtaCount: maxOf([0]),
      );
      expect(result.isLastBus, isFalse);
    });
  });
}
