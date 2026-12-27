import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/glass_bottom_nav.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('UI Stage 1 — Design Tokens', () {
    test('provides official HK operator and all 10 MTR line colors + dark stub', () {
      expect(HopHkTheme.operatorColor('KMB'), const Color(0xFFC62828));
      expect(HopHkTheme.operatorColor('CTB'), const Color(0xFFF59E0B));
      expect(HopHkTheme.operatorColor('LWB'), const Color(0xFFE65100));
      expect(HopHkTheme.operatorColor('GMB'), const Color(0xFF15803D));
      expect(HopHkTheme.operatorColor('FERRY'), const Color(0xFF0369A1));
      expect(HopHkTheme.operatorColor('TRAM'), const Color(0xFF047857));

      for (final line in ['ISL', 'TWL', 'KTL', 'EAL', 'TML', 'TKL', 'TCL', 'AEL', 'SIL', 'DRL']) {
        expect(HopHkTheme.mtrLineColor(line), isNot(equals(HopHkTheme.operatorColor('MTR'))));
      }

      expect(HopHkTheme.darkThemeStub().brightness, Brightness.dark);
      expect(HopHkTheme.serviceStatusColor(ServiceStatusTone.normal), HopHkTheme.statusNormal);
      expect(HopHkTheme.serviceStatusColor(ServiceStatusTone.amber), HopHkTheme.statusAmber);
      expect(HopHkTheme.serviceStatusColor(ServiceStatusTone.red), HopHkTheme.statusRed);
      expect(HopHkTheme.serviceStatusColor(ServiceStatusTone.grey), HopHkTheme.statusGrey);
    });

    testWidgets('4-state ServiceStatusIndicator renders dot/icon with zero redundant status words', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                ServiceStatusIndicator(tone: ServiceStatusTone.normal),
                ServiceStatusIndicator(tone: ServiceStatusTone.amber),
                ServiceStatusIndicator(tone: ServiceStatusTone.red),
                ServiceStatusIndicator(tone: ServiceStatusTone.grey),
              ],
            ),
          ),
        ),
      );

      expect(find.byType(ServiceStatusIndicator), findsNWidgets(4));
      for (final forbidden in [
        '服務正常',
        '服務中',
        '延誤或部分受阻',
        '暫停服務或嚴重受阻',
        '不在服務時間',
      ]) {
        expect(find.textContaining(forbidden), findsNothing);
      }
    });
  });

  group('UI Stage 1 — iOS 27 Liquid Glass 4-Tab Nav', () {
    testWidgets('renders fixed 4 tabs (附近/規劃/搜尋/收藏) and switches index', (tester) async {
      var selected = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) => Scaffold(
              body: Text('TAB_$selected'),
              bottomNavigationBar: GlassBottomNav(
                selectedIndex: selected,
                onSelected: (i) => setState(() => selected = i),
              ),
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('glass_bottom_nav')), findsOneWidget);
      expect(find.text('附近'), findsOneWidget);
      expect(find.text('規劃'), findsOneWidget);
      expect(find.text('搜尋'), findsOneWidget);
      expect(find.text('收藏'), findsOneWidget);
      expect(find.text('TAB_0'), findsOneWidget);

      await tester.tap(find.text('規劃'));
      await tester.pumpAndSettle();
      expect(find.text('TAB_1'), findsOneWidget);

      await tester.tap(find.text('搜尋'));
      await tester.pumpAndSettle();
      expect(find.text('TAB_2'), findsOneWidget);

      await tester.tap(find.text('收藏'));
      await tester.pumpAndSettle();
      expect(find.text('TAB_3'), findsOneWidget);
    });
  });

  group('UI Stage 1 — B Map-First Home', () {
    testWidgets('renders map, search pill, settings/offline buttons, draggable sheet, badges & zero excluded features', (tester) async {
      HomeMapFirstScreen.lastViewedCenter = null;
      var openedSearch = false;
      var openedSettings = false;
      var openedOffline = false;

      final dummyRepo = TransitRepository(DatabaseManager());
      final dummyEta = EtaCoordinator();

      const sampleRows = [
        NearbyDepartureRow(
          stop: TransitStop(
            stopUid: 'KMB:STOP1',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: 'ST01',
            nameZh: '沙田市中心總站',
            nameEn: 'Sha Tin Central',
            lat: 22.3820,
            lon: 114.1880,
          ),
          route: TransitRoute(
            routeUid: 'KMB:81:O:1',
            operatorCode: 'KMB',
            mode: 'bus',
            routeCode: '81',
            bound: 'O',
            svcType: '1',
            isJointOp: false,
            origZh: '禾輋',
            origEn: 'Wo Che',
            destZh: '佐敦',
            destEn: 'Jordan',
            active: true,
          ),
          distanceMeters: 180,
          walkMinutes: 3,
          etaLabel: '2 分鐘',
          statusTone: ServiceStatusTone.normal,
          isLive: true,
        ),
        NearbyDepartureRow(
          stop: TransitStop(
            stopUid: 'CTB:STOP2',
            operatorCode: 'CTB',
            mode: 'bus',
            stopCode: 'CT01',
            nameZh: '中環交易廣場',
            nameEn: 'Exchange Square',
            lat: 22.2830,
            lon: 114.1585,
          ),
          route: TransitRoute(
            routeUid: 'CTB:10:O:1',
            operatorCode: 'CTB',
            mode: 'bus',
            routeCode: '10',
            bound: 'O',
            svcType: '1',
            isJointOp: false,
            origZh: '堅尼地城',
            origEn: 'Kennedy Town',
            destZh: '北角碼頭',
            destEn: 'North Point Ferry Pier',
            active: true,
          ),
          distanceMeters: 250,
          walkMinutes: 4,
          etaLabel: '8 分鐘',
          statusTone: ServiceStatusTone.amber,
          isLive: true,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: HomeMapFirstScreen(
              repository: dummyRepo,
              etaCoordinator: dummyEta,
              onOpenSearch: () => openedSearch = true,
              onOpenSettings: () => openedSettings = true,
              onOpenOfflineMap: () => openedOffline = true,
              initialDepartures: sampleRows,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('home_map_first_flutter_map')), findsOneWidget);
      expect(find.byKey(const Key('home_nearby_departures_sheet')), findsOneWidget);
      expect(find.text('搜尋車站、路線或地點'), findsOneWidget);
      expect(find.text('附近班次'), findsOneWidget);
      expect(find.byKey(const Key('home_live_chip')), findsOneWidget);
      expect(find.text('81'), findsOneWidget);
      expect(find.text('KMB'), findsOneWidget);
      expect(find.text('10'), findsOneWidget);
      expect(find.text('CTB'), findsOneWidget);
      expect(find.text('2 分鐘'), findsOneWidget);
      expect(find.text('3 分鐘 · 180m'), findsOneWidget);

      // Verify actions fire cleanly.
      await tester.tap(find.byKey(const Key('home_search_pill')));
      await tester.tap(find.byKey(const Key('home_settings_button')));
      await tester.tap(find.byKey(const Key('home_offline_map_button')));
      expect(openedSearch, isTrue);
      expect(openedSettings, isTrue);
      expect(openedOffline, isTrue);

      // Verify excluded features are absent.
      expect(find.textContaining('補貼'), findsNothing);
      expect(find.textContaining('語音'), findsNothing);
      expect(find.textContaining('分享'), findsNothing);
      expect(find.textContaining('無障礙'), findsNothing);
      expect(find.byIcon(Icons.mic), findsNothing);
      expect(find.byIcon(Icons.share), findsNothing);
    });
  });
}
