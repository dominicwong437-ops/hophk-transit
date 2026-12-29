import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/data/update_manager.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/map/location_provider.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/places/smart_search_utils.dart';
import 'package:hophk_transit/reminders/journey_reminder_service.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/route_search_screen.dart';
import 'package:hophk_transit/ui/settings_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/timeline_formatters.dart';
import 'package:hophk_transit/ui/widgets/operator_badge.dart';
import 'package:hophk_transit/ui/widgets/walk_leg_map_sheet.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeDbManager extends DatabaseManager {
  @override
  bool get isInitialized => true;

  @override
  DatabaseVersionInfo get currentVersionInfo => const DatabaseVersionInfo(
        dataVersion: '20261228T013334Z',
        path: '/tmp/test.db',
        sha256: 'abc123',
        isSeed: false,
        hasLastKnownGood: false,
      );
}

class _FakeUpdateManager extends UpdateManager {
  _FakeUpdateManager(DatabaseManager db)
      : super(databaseManager: db, latestUrl: 'https://example.com/latest.json');
}

class _FakeLocationProvider implements LocationProvider {
  @override
  Future<LocationResult> requestCurrentPosition() async {
    return const LocationResult.granted(lat: 22.3193, lon: 114.1694);
  }
}

class _FakePermissionSource implements NotificationPermissionSource {
  @override
  Future<NotificationPermissionStatus> getNotificationPermissionStatus() async =>
      NotificationPermissionStatus.granted;

  @override
  Future<ReminderPermissionResult> requestNotificationPermission() async =>
      ReminderPermissionResult.granted;

  @override
  Future<bool> canScheduleExactAlarms() async => true;

  @override
  Future<void> openAppSettings() async {}

  @override
  Future<void> openExactAlarmSettings() async {}
}

class _FakeBatchCRepo extends TransitRepository {
  _FakeBatchCRepo(DatabaseManager db, {this.routes = const [], this.detail})
      : super(db);

  final List<TransitRoute> routes;
  final RouteDetail? detail;

  @override
  Future<List<TransitRoute>> searchRoutes({
    String query = '',
    String? operatorFilter,
    int limit = 60,
  }) async {
    return routes;
  }

  @override
  Future<Map<String, double>> findNearestStopDistancesForRoutes(
    List<String> routeUids,
    double userLat,
    double userLon,
  ) async =>
      const {};

  @override
  Future<RouteDetail?> getRouteDetail(String routeUid) async => detail;

  @override
  Future<RouteShape?> loadRouteShape(String routeUid) async => null;

  @override
  Future<List<NearbyStopInfo>> findNearbyStops({
    required double lat,
    required double lon,
    double radiusMeters = 800.0,
    String? modeFilter,
    int limit = 80,
    bool includeRoutes = true,
  }) async {
    return const [
      NearbyStopInfo(
        stop: TransitStop(
          stopUid: 'GMB:STOP:1',
          operatorCode: 'GMB',
          stopCode: 'S1',
          nameEn: 'Tai Po Market (JoyYou Card holders)',
          nameZh: '大埔墟站（持有樂悠卡乘客適用）',
          lat: 22.4446,
          lon: 114.1704,
          mode: 'gmb',
        ),
        distanceMeters: 120,
        servingRoutes: [
          TransitRoute(
            routeUid: 'GMB:NT-45:O:1',
            operatorCode: 'GMB',
            mode: 'gmb',
            routeCode: 'NT-45',
            bound: 'O',
            svcType: '1',
            origEn: 'Tai Po Market',
            origZh: '大埔墟站',
            destEn: 'Sha Tin',
            destZh: '沙田（持有樂悠卡享優惠）',
            isJointOp: false,
          ),
        ],
      ),
    ];
  }
}

double _contrastRatio(Color a, Color b) {
  final l1 = a.computeLuminance();
  final l2 = b.computeLuminance();
  final lighter = l1 > l2 ? l1 : l2;
  final darker = l1 > l2 ? l2 : l1;
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('BATCH C — Item 1: GMB Badge Region-Prefix Stripping (Display-Only)', () {
    test('stripGmbRegionPrefix strips HK-/NT-/KLN- for GMB only', () {
      expect(stripGmbRegionPrefix('GMB', 'HK-1'), '1');
      expect(stripGmbRegionPrefix('GMB', 'NT-45'), '45');
      expect(stripGmbRegionPrefix('GMB', 'KLN-8'), '8');
      expect(stripGmbRegionPrefix('gmb', 'nt-43M'), '43M');
      expect(stripGmbRegionPrefix('GMB', '43M'), '43M');
      // Non-GMB operators are untouched.
      expect(stripGmbRegionPrefix('KMB', 'NT-1'), 'NT-1');
      expect(stripGmbRegionPrefix('CTB', 'HK-1'), 'HK-1');
    });

    test('formatTransitBadgeLabel strips GMB prefix while preserving other codes', () {
      expect(
        formatTransitBadgeLabel(operatorCode: 'GMB', routeCode: 'NT-45'),
        '45',
      );
      expect(
        formatTransitBadgeLabel(operatorCode: 'GMB', routeCode: 'HK-28'),
        '28',
      );
      expect(
        formatTransitBadgeLabel(operatorCode: 'GMB', routeCode: 'KLN-54S'),
        '54S',
      );
      expect(
        formatTransitBadgeLabel(operatorCode: 'KMB', routeCode: '60X'),
        '60X',
      );
    });

    testWidgets('OperatorRouteBadge renders stripped GMB codes cleanly', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: const Scaffold(
            body: Wrap(
              children: [
                OperatorRouteBadge(operatorCode: 'GMB', routeCode: 'HK-1', compact: true),
                OperatorRouteBadge(operatorCode: 'GMB', routeCode: 'NT-45', compact: true),
                OperatorRouteBadge(operatorCode: 'GMB', routeCode: 'KLN-8', compact: true),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('1'), findsOneWidget);
      expect(find.text('45'), findsOneWidget);
      expect(find.text('8'), findsOneWidget);
      expect(find.textContaining('HK-'), findsNothing);
      expect(find.textContaining('NT-'), findsNothing);
      expect(find.textContaining('KLN-'), findsNothing);
    });
  });

  group('BATCH C — Item 2: stripConcessionParenthetical wired across UI', () {
    testWidgets('RouteSearchScreen strips concession parentheticals from route and stop names', (tester) async {
      final dbMgr = _FakeDbManager();
      final repo = _FakeBatchCRepo(
        dbMgr,
        routes: const [
          TransitRoute(
            routeUid: 'GMB:NT-45:O:1',
            operatorCode: 'GMB',
            mode: 'gmb',
            routeCode: 'NT-45',
            bound: 'O',
            svcType: '1',
            origEn: 'Central',
            origZh: '中環',
            destEn: 'Causeway Bay',
            destZh: '銅鑼灣（持有樂悠卡\$2優惠）',
            isJointOp: false,
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteSearchScreen(
            repository: repo,
            databaseManager: dbMgr,
            updateManager: _FakeUpdateManager(dbMgr),
            etaCoordinator: EtaCoordinator(),
            suggestedStops: const [
              TransitStop(
                stopUid: 'S1',
                operatorCode: 'GMB',
                stopCode: 'S1',
                nameEn: 'Wan Chai',
                nameZh: '灣仔站（持有樂悠卡適用）',
                lat: 22.277,
                lon: 114.173,
                mode: 'gmb',
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('樂悠卡'), findsNothing);
      expect(find.textContaining('銅鑼灣'), findsOneWidget);
      expect(find.text('45'), findsOneWidget);
      expect(find.textContaining('NT-'), findsNothing);
    });

    testWidgets('RouteDetailScreen strips concession parentheticals from header and stop list', (tester) async {
      final dbMgr = _FakeDbManager();
      const route = TransitRoute(
        routeUid: 'GMB:HK-1:O:1',
        operatorCode: 'GMB',
        mode: 'gmb',
        routeCode: 'HK-1',
        bound: 'O',
        svcType: '1',
        origEn: 'Central',
        origZh: '中環',
        destEn: 'Peak',
        destZh: '山頂（持有樂悠卡\$2）',
        isJointOp: false,
      );
      final repo = _FakeBatchCRepo(
        dbMgr,
        detail: const RouteDetail(
          route: route,
          stops: [
            RouteStopEntry(
              routeUid: 'GMB:HK-1:O:1',
              seq: 1,
              stop: TransitStop(
                stopUid: 'GMB:S1',
                operatorCode: 'GMB',
                stopCode: 'S1',
                nameEn: 'Central (Exchange Square)',
                nameZh: '中環（持有樂悠卡乘客適用）',
                lat: 22.283,
                lon: 114.158,
                mode: 'gmb',
              ),
              hasEta: false,
            ),
          ],
          firstLast: [],
          siblingDirections: [],
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteDetailScreen(
            initialRouteUid: route.routeUid,
            repository: repo,
            etaCoordinator: EtaCoordinator(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('樂悠卡'), findsNothing);
      expect(find.textContaining('山頂'), findsWidgets);
      expect(find.text('1'), findsWidgets);
      expect(find.textContaining('HK-'), findsNothing);
    });

    testWidgets('HomeMapFirstScreen strips concession parentheticals on nearby departure rows', (tester) async {
      final dbMgr = _FakeDbManager();
      final repo = _FakeBatchCRepo(dbMgr);

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: HomeMapFirstScreen(
            repository: repo,
            etaCoordinator: EtaCoordinator(),
            locationProvider: _FakeLocationProvider(),
            onOpenSearch: () {},
            onOpenSettings: () {},
            onOpenOfflineMap: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('樂悠卡'), findsNothing);
    });

    test('NearbyMapScreen wires stripConcessionParenthetical on pole card', () {
      final src = File('lib/ui/nearby_map_screen.dart').readAsStringSync();
      expect(src.contains('stripConcessionParenthetical(s.nameZh)'), isTrue);
      expect(src.contains('stripConcessionParenthetical('), isTrue);
    });

    test('JourneyPlannerScreen wires stripConcessionParenthetical in _zhStopLabel', () {
      final src = File('lib/ui/journey_planner_screen.dart').readAsStringSync();
      expect(src.contains('stripConcessionParenthetical(raw)'), isTrue);
    });
  });

  group('BATCH C — Item 3: Force LIGHT Basemap on All 4 Map Surfaces', () {
    test('All 4 map surfaces use HopHkOfflineVectorLayer forced light basemap', () {
      const files = [
        'lib/ui/home_map_first_screen.dart',
        'lib/ui/nearby_map_screen.dart',
        'lib/ui/widgets/route_shape_map_card.dart',
        'lib/ui/widgets/walk_leg_map_sheet.dart',
      ];
      for (final path in files) {
        final content = File(path).readAsStringSync();
        expect(
          content.contains('HopHkOfflineVectorLayer('),
          isTrue,
          reason: '$path must render forced-light HopHkOfflineVectorLayer',
        );
        expect(
          content.contains('brightness: isDark ? Brightness.dark : Brightness.light'),
          isFalse,
          reason: '$path must NOT switch basemap to dark mode',
        );
        expect(
          content.contains('brightness: Theme.of(context).brightness'),
          isFalse,
          reason: '$path must NOT follow app brightness for basemap',
        );
      }
      final adapter = File('lib/map/offline_vector_map_adapter.dart').readAsStringSync();
      expect(
        adapter.contains('buildDeclutteredProtomapsTheme(brightness: Brightness.light)'),
        isTrue,
        reason: 'Shared vector adapter must force Brightness.light basemap',
      );
    });
  });

  group('BATCH C — Item 4: Light + Dark Contrast Fixes', () {
    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      final label = mode == ThemeMode.dark ? 'Dark' : 'Light';
      final theme =
          mode == ThemeMode.dark ? HopHkTheme.darkTheme() : HopHkTheme.lightTheme();

      testWidgets('Settings 檢查資料更新 button has readable contrast ($label)', (tester) async {
        final dbMgr = _FakeDbManager();
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: SettingsScreen(
              permissionSource: _FakePermissionSource(),
              databaseManager: dbMgr,
              updateManager: _FakeUpdateManager(dbMgr),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final btnFinder = find.byKey(const Key('settings_update_data_button'));
        expect(btnFinder, findsOneWidget);
        final btn = tester.widget<FilledButton>(btnFinder);
        final bg = btn.style?.backgroundColor?.resolve({}) ?? theme.colorScheme.primary;
        final fg = btn.style?.foregroundColor?.resolve({}) ?? theme.colorScheme.onPrimary;
        expect(_contrastRatio(bg, fg), greaterThanOrEqualTo(4.5));
      });

      testWidgets('RouteSearchScreen header & fav bar share consistent surface bg ($label)', (tester) async {
        final dbMgr = _FakeDbManager();
        final repo = _FakeBatchCRepo(dbMgr);
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: RouteSearchScreen(
              repository: repo,
              databaseManager: dbMgr,
              updateManager: _FakeUpdateManager(dbMgr),
              etaCoordinator: EtaCoordinator(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final colors = theme.extension<HopHkColors>()!;
        final header = tester.widget<Container>(
          find.byKey(const Key('search_header_container')),
        );
        expect(header.color, colors.cardSurface);
        expect(_contrastRatio(colors.cardSurface, colors.textPrimary), greaterThanOrEqualTo(4.5));
        expect(_contrastRatio(colors.surfaceBg, colors.textPrimary), greaterThanOrEqualTo(4.5));
      });

      testWidgets('WalkLegMapScreen bottom info card follows theme surface & contrast ($label)', (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: const WalkLegMapScreen(
              fromLabel: '尖沙咀（九龍站）',
              toLabel: '灣仔 (香港會議展覽中心)',
              start: LatLng(22.2988, 114.1722),
              end: LatLng(22.2830, 114.1731),
              durationMinutes: 6,
              distanceMeters: 420,
              hint: '含過馬路',
            ),
          ),
        );
        await tester.pumpAndSettle();

        final colors = theme.extension<HopHkColors>()!;
        final card = tester.widget<Container>(
          find.byKey(const Key('walk_map_info_card')),
        );
        final dec = card.decoration! as BoxDecoration;
        expect(dec.color!.a, greaterThan(0.9));
        if (mode == ThemeMode.dark) {
          expect(dec.color!.computeLuminance(), lessThan(0.2));
        } else {
          expect(dec.color!.computeLuminance(), greaterThan(0.8));
        }
        expect(_contrastRatio(dec.color!, colors.textPrimary), greaterThanOrEqualTo(4.5));
        // Alias simplification applied on WalkLegMapScreen label.
        expect(find.text('九龍站 → 灣仔(會展)'), findsOneWidget);
      });
    }
  });

  group('BATCH C — Item 5: Planner Copy & Alias Simplification', () {
    test('formatNextDeparturesLabel returns null for custom departure (BATCH F)', () {
      final label = formatNextDeparturesLabel(
        isCustomDeparture: true,
        etaChecked: false,
        liveEtaMinutes: const [],
        minEtaMinutes: 0,
        estimatedWaitMinutes: 7,
      );
      expect(label, isNull);
    });

    test('simplifyTransitDisplayName applies real bbi-direction-alias-seed.json aliases', () {
      expect(simplifyTransitDisplayName('灣仔 (香港會議展覽中心)'), '灣仔(會展)');
      expect(simplifyTransitDisplayName('尖沙咀（九龍站）'), '九龍站');
      expect(simplifyTransitDisplayName('中環 (渡輪碼頭)'), '中環碼頭');
      expect(simplifyTransitDisplayName('將軍澳 (康盛花園)'), '康盛花園');
    });

    test('Zero "Current location", zero 預約時段, zero Cantonese colloquialisms in app/lib', () {
      final libDir = Directory('lib');
      final cantonese = RegExp(r'[唔嘅喺咗啲]');
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final text = entity.readAsStringSync();
        expect(
          text.contains('Current location'),
          isFalse,
          reason: '${entity.path} contains "Current location"',
        );
        expect(
          text.contains('預約時段'),
          isFalse,
          reason: '${entity.path} contains "預約時段"',
        );
        expect(
          cantonese.hasMatch(text),
          isFalse,
          reason: '${entity.path} contains Cantonese colloquialism',
        );
      }
    });
  });

  const captureBatchC = bool.fromEnvironment('CAPTURE_BATCH_C');
  if (captureBatchC) {
    testWidgets('BATCH C contrast PNG capture (Light + Dark)', (tester) async {
      const outDir = '/tmp/hophk_batch_c_screenshots';
      Directory(outDir).createSync(recursive: true);

      Future<void> loadFont(String family, List<String> paths) async {
        final loader = FontLoader(family);
        for (final p in paths) {
          final bytes = await File(p).readAsBytes();
          loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
        }
        await loader.load();
      }

      await tester.runAsync(() async {
        await loadFont('MaterialIcons', [
          '/opt/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
        ]);
        await loadFont('Roboto', [
          '/opt/flutter/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf',
          '/opt/flutter/bin/cache/artifacts/material_fonts/Roboto-Medium.ttf',
          '/opt/flutter/bin/cache/artifacts/material_fonts/Roboto-Bold.ttf',
        ]);
        await loadFont('NotoSansCJK', [
          '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc',
          '/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc',
        ]);
      });

      ThemeData withFonts(ThemeData base) => base.copyWith(
            textTheme: base.textTheme.apply(
              fontFamily: 'Roboto',
              fontFamilyFallback: const ['NotoSansCJK'],
            ),
          );

      tester.view.physicalSize = const Size(390 * 2, 844 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      Future<void> savePng(String name, ThemeData theme, Widget child) async {
        final key = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: withFonts(theme),
            home: RepaintBoundary(key: key, child: child),
          ),
        );
        await tester.pumpAndSettle();
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        await tester.runAsync(() async {
          final img = await boundary.toImage(pixelRatio: 2.0);
          final byteData =
              await img.toByteData(format: ui.ImageByteFormat.png);
          File('$outDir/$name.png')
              .writeAsBytesSync(byteData!.buffer.asUint8List());
        });
      }

      final dbMgr = _FakeDbManager();
      final repo = _FakeBatchCRepo(
        dbMgr,
        routes: const [
          TransitRoute(
            routeUid: 'GMB:NT-45:O:1',
            operatorCode: 'GMB',
            mode: 'gmb',
            routeCode: 'NT-45',
            bound: 'O',
            svcType: '1',
            origEn: 'Tai Po Market',
            origZh: '大埔墟站',
            destEn: 'Wan Chai (HKCEC)',
            destZh: '灣仔 (香港會議展覽中心)（持有樂悠卡\$2）',
            isJointOp: false,
          ),
        ],
      );

      for (final entry in [
        ('light', HopHkTheme.lightTheme()),
        ('dark', HopHkTheme.darkTheme()),
      ]) {
        await savePng(
          'settings_${entry.$1}',
          entry.$2,
          SettingsScreen(
            permissionSource: _FakePermissionSource(),
            databaseManager: dbMgr,
            updateManager: _FakeUpdateManager(dbMgr),
          ),
        );
        await savePng(
          'search_${entry.$1}',
          entry.$2,
          RouteSearchScreen(
            repository: repo,
            databaseManager: dbMgr,
            updateManager: _FakeUpdateManager(dbMgr),
            etaCoordinator: EtaCoordinator(),
          ),
        );
        await savePng(
          'walk_map_${entry.$1}',
          entry.$2,
          const WalkLegMapScreen(
            fromLabel: '尖沙咀（九龍站）',
            toLabel: '灣仔 (香港會議展覽中心)',
            start: LatLng(22.2988, 114.1722),
            end: LatLng(22.2830, 114.1731),
            durationMinutes: 6,
            distanceMeters: 420,
            hint: '含過馬路',
          ),
        );
      }
    });
  }
}
