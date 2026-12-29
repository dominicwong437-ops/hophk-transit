import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/bbi_query_sheet.dart';
import 'package:hophk_transit/ui/widgets/itinerary_card.dart';
import 'package:hophk_transit/ui/widgets/ui_state_views.dart';
import 'package:hophk_transit/ui/widgets/walk_leg_map_sheet.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _StubEtaCoordinator extends EtaCoordinator {
  _StubEtaCoordinator(this._result);
  final EtaResult _result;

  @override
  Future<EtaResult> fetchEta(EtaQuery query, {bool forceRefresh = false}) async {
    return _result;
  }
}

TransitRoute _sampleRoute() => const TransitRoute(
      routeUid: 'KMB:81:O:1',
      operatorCode: 'KMB',
      mode: 'BUS',
      routeCode: '81',
      bound: 'O',
      svcType: '1',
      isJointOp: false,
      origEn: 'Wo Che',
      origZh: '禾輋',
      destEn: 'Jordan',
      destZh: '佐敦',
    );

TransitStop _sampleStop() => const TransitStop(
      stopUid: 'STOP:1',
      operatorCode: 'KMB',
      stopCode: 'KMB001',
      mode: 'BUS',
      nameEn: 'Sha Tin Central',
      nameZh: '沙田市中心',
      lat: 22.3821,
      lon: 114.1887,
    );

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('UI-ALL-6 Audit Tests', () {
    test('Codebase-wide sweep: zero unmigrated HopHkTheme.etaChipColors( calls in app/lib/', () {
      final libDir = Directory('lib');
      expect(libDir.existsSync(), isTrue);
      final offenders = <String>[];
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final lines = entity.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          if (line.contains('etaChipColors(') &&
              !line.contains('static EtaChipColors etaChipColors(')) {
            offenders.add('${entity.path}:${i + 1}: ${line.trim()}');
          }
        }
      }
      expect(offenders, isEmpty, reason: 'Unmigrated etaChipColors( calls: $offenders');
    });

    testWidgets('Light & Dark HopHkColors.of(context) provide distinct accessible surfaces', (tester) async {
      late HopHkColors lightColors;
      late HopHkColors darkColors;

      await tester.pumpWidget(
        MaterialApp(
          home: Column(
            children: [
              Theme(
                data: HopHkTheme.lightTheme(),
                child: Builder(
                  builder: (context) {
                    lightColors = HopHkColors.of(context);
                    return const SizedBox.shrink();
                  },
                ),
              ),
              Theme(
                data: HopHkTheme.darkTheme(),
                child: Builder(
                  builder: (context) {
                    darkColors = HopHkColors.of(context);
                    return const SizedBox.shrink();
                  },
                ),
              ),
            ],
          ),
        ),
      );

      expect(lightColors.cardSurface, isNot(equals(darkColors.cardSurface)));
      expect(lightColors.textPrimary, isNot(equals(darkColors.textPrimary)));
    });

    testWidgets('BbiQuerySheet production empty state shows 暫未有已核實資料 (never 沒有優惠)', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.darkTheme(),
          home: const Scaffold(
            body: BbiQuerySheet(
              routeCode: '81',
              operatorCode: 'KMB',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(HopHkUnverifiedDataNotice), findsOneWidget);
      expect(find.text('暫未有已核實資料'), findsOneWidget);
      expect(find.textContaining('沒有優惠'), findsNothing);
    });

    testWidgets('BbiQuerySheet preview fixture injection supports toggle, buckets, expand, and walk hint', (tester) async {
      const fixtures = [
        BbiQueryEntry(
          direction: BbiQueryDirection.outbound,
          counterpartOperatorCode: 'KMB',
          counterpartRouteCode: '86',
          counterpartDestZh: '黃泥頭',
          transferStopNameZh: '沙田市中心',
          isFreeSecondLeg: true,
          discountedFareCents: 0,
          windowMinutes: 150,
          conditionLabels: ['八達通限定'],
          sourceAttribution: '九巴官方轉乘表（預覽測試資料）',
          walkOriginStopNameZh: '沙田站',
          walkStart: LatLng(22.3821, 114.1877),
          walkEnd: LatLng(22.3826, 114.1890),
          walkDistanceMeters: 140,
          walkDurationMinutes: 2,
        ),
        BbiQueryEntry(
          direction: BbiQueryDirection.inbound,
          counterpartOperatorCode: 'CTB',
          counterpartRouteCode: '170',
          counterpartDestZh: '華富（中）',
          transferStopNameZh: '紅磡海底隧道',
          isFreeSecondLeg: false,
          discountCents: 420,
          discountedFareCents: 680,
          sourceAttribution: '測試資料',
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: const Scaffold(
            body: BbiQuerySheet(
              routeCode: '81',
              operatorCode: 'KMB',
              entries: fixtures,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('次程免費'), findsWidgets);
      expect(find.text('往 黃泥頭'), findsOneWidget);

      await tester.tap(find.text('往 黃泥頭'));
      await tester.pumpAndSettle();
      expect(find.text('折後次程車費'), findsOneWidget);
      expect(find.text('八達通限定'), findsOneWidget);

      // Toggle to 轉入（轉乘至本路線）
      await tester.tap(find.byKey(const Key('bbi_toggle_inbound')));
      await tester.pumpAndSettle();
      expect(find.text('減 \$4.2'), findsWidgets);
      expect(find.text('往 華富（中）'), findsOneWidget);
    });

    testWidgets('Unified RouteDetailScreen in Dark Mode renders inline per-stop ETA and zero Stop code:', (tester) async {
      final now = DateTime.utc(2026, 12, 28, 2, 0);
      final coord = _StubEtaCoordinator(
        EtaResult(
          operatorCode: 'KMB',
          status: EtaStatus.live,
          fetchedAt: now,
          dataTimestamp: now,
          entries: [
            EtaEntry(
              minutes: 5,
              etaTime: now.add(const Duration(minutes: 5)),
              destinationZh: '佐敦',
              destinationEn: 'Jordan',
            ),
            EtaEntry(
              minutes: 14,
              etaTime: now.add(const Duration(minutes: 14)),
              destinationZh: '佐敦',
              destinationEn: 'Jordan',
            ),
          ],
        ),
      );
      final route = _sampleRoute();
      final stop = _sampleStop();

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.darkTheme(),
          home: RouteDetailScreen(
            initialRouteUid: route.routeUid,
            repository: TransitRepository(DatabaseManager()),
            etaCoordinator: coord,
            nowFn: () => now,
            initialDetail: RouteDetail(
              route: route,
              stops: [
                RouteStopEntry(
                  routeUid: route.routeUid,
                  seq: 1,
                  hasEta: true,
                  stop: stop,
                ),
              ],
              firstLast: const [],
              siblingDirections: const [],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('route_detail_inline_eta_1')), findsOneWidget);
      expect(find.text('5 · 14 分'), findsOneWidget);
      expect(find.textContaining('Stop code:'), findsNothing);
    });

    testWidgets('HomeMapFirstScreen in Dark Mode displays compact offline-map prompt banner when pack is absent', (tester) async {
      final repo = TransitRepository(DatabaseManager());
      final coord = _StubEtaCoordinator(
        EtaResult(
          operatorCode: 'KMB',
          status: EtaStatus.live,
          fetchedAt: DateTime.utc(2026, 12, 28, 2, 0),
          entries: const [],
        ),
      );
      var tappedOfflineMap = false;

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.darkTheme(),
          home: Scaffold(
            body: HomeMapFirstScreen(
              repository: repo,
              etaCoordinator: coord,
              initialDepartures: [
                NearbyDepartureRow(
                  stop: _sampleStop(),
                  route: _sampleRoute(),
                  distanceMeters: 150,
                  walkMinutes: 2,
                  etaLabel: '4 分',
                  isLive: true,
                ),
              ],
              onOpenSearch: () {},
              onOpenSettings: () {},
              onOpenOfflineMap: () => tappedOfflineMap = true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('home_offline_map_prompt_banner')), findsOneWidget);
      await tester.tap(find.byKey(const Key('home_offline_map_prompt_banner')));
      expect(tappedOfflineMap, isTrue);
    });

    testWidgets('ItineraryCard enforces NO status dot rule (zero ServiceStatusIndicator)', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.darkTheme(),
          home: Scaffold(
            body: ItineraryCard(
              totalMinutes: 28,
              arrivalClockLabel: '10:28',
              fareLabel: '\$8.9',
              statusTone: ServiceStatusTone.normal,
              countdownLabel: '4 分鐘',
              boardingStopName: '沙田市中心',
              transferCount: 0,
              expanded: false,
              onToggleExpanded: () {},
              segments: const [
                ItineraryBarSegment(
                  durationSec: 1680,
                  label: '81',
                  color: Color(0xFFDC2626),
                ),
              ],
              timelineLegs: const [],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ServiceStatusIndicator), findsNothing);
    });

    test('Codebase-wide sweep: zero colloquial Cantonese characters in app/lib/', () {
      final libDir = Directory('lib');
      expect(libDir.existsSync(), isTrue);
      final pattern = RegExp(r'[唔嘅喺咗啲]');
      final offenders = <String>[];
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final lines = entity.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          if (pattern.hasMatch(lines[i])) {
            offenders.add('${entity.path}:${i + 1}: ${lines[i].trim()}');
          }
        }
      }
      expect(offenders, isEmpty, reason: 'Colloquial Cantonese found: $offenders');
    });

    testWidgets('WalkLegMapScreen renders cleanly in Light & Dark Mode', (tester) async {
      for (final theme in [HopHkTheme.lightTheme(), HopHkTheme.darkTheme()]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: const WalkLegMapScreen(
              fromLabel: '沙田站',
              toLabel: '沙田市中心',
              start: LatLng(22.3821, 114.1877),
              end: LatLng(22.3826, 114.1890),
              durationMinutes: 2,
              distanceMeters: 140,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('walk_leg_map_title')), findsOneWidget);
        expect(find.byKey(const Key('walk_leg_map_summary')), findsOneWidget);
      }
    });
  });
}
