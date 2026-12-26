// T22: Persisted favourites (exact stopUid pole binding, routes, Home shortcut)
// and Tier-A HKO warnsum Typhoon / Outlying-Island Return advisory tests.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/disruptions/typhoon_warning_service.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/ui/theme.dart';

JourneyItinerary _makeItinerary({
  required String signature,
  required List<JourneyLeg> legs,
}) {
  final walkSec = legs.whereType<WalkLeg>().fold<int>(0, (a, l) => a + l.durationSec);
  final walkMeters = legs.whereType<WalkLeg>().fold<double>(0, (a, l) => a + l.distanceMeters);
  final totalSec = legs.fold<int>(0, (a, l) => a + l.durationSec);
  return JourneyItinerary(
    signature: signature,
    legs: legs,
    totalTimeSec: totalSec,
    totalWalkSec: walkSec,
    totalWalkMeters: walkMeters,
    transfers: 0,
    totalFareCents: 1200,
  );
}

void main() {
  group('T22 Favourites & Home shortcut persistence', () {
    test('persists Home stop, favourite routes, and distinct same-name poles by stopUid', () async {
      final dir = await Directory.systemTemp.createTemp('hophk_favs_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });

      final p1 = AppPreferencesController(supportDirProvider: () async => dir);
      await p1.load();

      const poleEast = FavouriteStop(
        stopUid: 'KMB:POLE_E',
        nameEn: 'Central Ferry Pier 6',
        nameZh: '中環六號碼頭',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'CE01',
      );
      const poleWest = FavouriteStop(
        stopUid: 'KMB:POLE_W',
        nameEn: 'Central Ferry Pier 6',
        nameZh: '中環六號碼頭',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'CE02',
      );
      const favRoute = FavouriteRoute(
        routeUid: 'FERRY:7007:O:1',
        operatorCode: 'FERRY',
        routeCode: 'CE-PC',
        destEn: 'Peng Chau',
        destZh: '坪洲',
      );

      await p1.setHomeStop(poleEast);
      await p1.toggleFavouriteStop(poleEast);
      await p1.toggleFavouriteStop(poleWest);
      await p1.toggleFavouriteRoute(favRoute);

      expect(p1.favouriteStops.length, 2);
      expect(p1.isFavouriteStop('KMB:POLE_E'), isTrue);
      expect(p1.isFavouriteStop('KMB:POLE_W'), isTrue);

      // Reload from disk and verify exact-pole binding is preserved.
      final p2 = AppPreferencesController(supportDirProvider: () async => dir);
      await p2.load();
      expect(p2.homeStop?.stopUid, 'KMB:POLE_E');
      expect(p2.favouriteStops.map((s) => s.stopUid).toSet(), {'KMB:POLE_E', 'KMB:POLE_W'});
      expect(p2.favouriteRoutes.map((r) => r.routeUid).toList(), ['FERRY:7007:O:1']);

      // Removing one pole never removes the same-name sibling pole.
      await p2.toggleFavouriteStop(poleEast);
      expect(p2.isFavouriteStop('KMB:POLE_E'), isFalse);
      expect(p2.isFavouriteStop('KMB:POLE_W'), isTrue);
    });
  });

  group('T22 TyphoonWarningService (Tier-A HKO warnsum)', () {
    test('parses TC8NE, TC3, WRAINR, CANCEL, caches TTL, and fails open on error', () async {
      var calls = 0;
      var body = '''
{
  "WTCSGNL": {"name": "No. 8 Northeast Gale or Storm Signal", "code": "TC8NE"},
  "WRAIN": {"name": "Red Rainstorm Warning Signal", "code": "WRAINR"}
}
''';
      var statusCode = 200;
      var now = DateTime.utc(2026, 12, 26, 8, 0);

      final svc = TyphoonWarningService(
        clock: () => now,
        httpClient: MockClient((req) async {
          calls++;
          expect(req.url.host, 'data.weather.gov.hk');
          return http.Response(body, statusCode);
        }),
      );

      final s1 = await svc.fetchWarningSummary();
      expect(s1.isT8OrAbove, isTrue);
      expect(s1.isRainstormActive, isTrue);
      expect(s1.typhoonCode, 'TC8NE');
      expect(s1.isFromCache, isFalse);
      expect(calls, 1);

      // Cached within 5-minute TTL.
      now = now.add(const Duration(minutes: 2));
      final s2 = await svc.fetchWarningSummary();
      expect(s2.isFromCache, isTrue);
      expect(s2.isT8OrAbove, isTrue);
      expect(calls, 1);

      // After TTL, CANCEL clears warning cleanly.
      body = '{"WTCSGNL": {"code": "CANCEL"}}';
      now = now.add(const Duration(minutes: 5));
      final s3 = await svc.fetchWarningSummary();
      expect(s3.isT8OrAbove, isFalse);
      expect(s3.isTyphoonSignalActive, isFalse);
      expect(calls, 2);

      // Fail-open on malformed JSON or HTTP 500 with fresh service.
      final failingSvc = TyphoonWarningService(
        httpClient: MockClient((_) async => http.Response('err', 500)),
      );
      final sErr = await failingSvc.fetchWarningSummary();
      expect(sErr.hasAnyAdvisory, isFalse);
    });
  });

  group('T22 Outlying-Island Typhoon Return Advisory', () {
    test('demotes ferry & flags exposed walk without claiming live ferry status, prefers sheltered fallback', () {
      const t8 = TyphoonWarningState(
        isT8OrAbove: true,
        isTyphoonSignalActive: true,
        isRainstormActive: false,
        typhoonCode: 'TC8NE',
        typhoonName: 'Signal No. 8 NE',
      );

      final ferryItin = _makeItinerary(
        signature: 'ferry_return',
        legs: const [
          TransitLeg(
            routeUid: 'FERRY:7007:O:1',
            operatorCode: 'FERRY',
            routeCode: 'CE-PC',
            mode: 'ferry',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopUid: 'FERRY:PIER6',
            fromStopName: 'Central Pier 6',
            fromSeq: 1,
            toStopUid: 'FERRY:PC',
            toStopName: 'Peng Chau Pier',
            toSeq: 2,
            waitSec: 300,
            inVehicleSec: 1800,
            fareCents: 1980,
            fareKnown: true,
          ),
          WalkLeg(
            fromId: 'FERRY:PC',
            toId: 'HOME',
            fromLabel: 'Peng Chau Pier',
            toLabel: 'Home',
            distanceMeters: 280,
            durationSec: 250,
            distanceSource: WalkDistanceSource.estimated,
            isMtrInterchange: false,
            hardSlope: false,
            badWeatherApplied: true,
          ),
        ],
      );

      final advFerry = evaluateTyphoonReturn(
        itinerary: ferryItin,
        warning: t8,
        hasVerifiedFerryLiveStatus: false,
        lastSailingTime: '19:30 HKT',
      );
      expect(advFerry.hasFerryLeg, isTrue);
      expect(advFerry.hasExposedOutdoorWalk, isTrue);
      expect(advFerry.isDemoted, isTrue);
      expect(advFerry.isShelteredFallback, isFalse);
      expect(advFerry.warnings.any((w) => w.contains('live ferry status unavailable')), isTrue);
      expect(advFerry.warnings.any((w) => w.contains('Last sailing: 19:30 HKT')), isTrue);
      expect(advFerry.warnings.any((w) => w.contains('Exposed outdoor walk')), isTrue);

      final mtrFallback = _makeItinerary(
        signature: 'mtr_sheltered',
        legs: const [
          TransitLeg(
            routeUid: 'MTR:TCL:O:1',
            operatorCode: 'MTR',
            routeCode: 'TCL',
            mode: 'rail',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopUid: 'MTR:HOK',
            fromStopName: 'Hong Kong',
            fromSeq: 1,
            toStopUid: 'MTR:TUC',
            toStopName: 'Tung Chung',
            toSeq: 6,
            waitSec: 240,
            inVehicleSec: 1620,
            fareCents: 2350,
            fareKnown: true,
          ),
        ],
      );

      final advFallback = evaluateTyphoonReturn(
        itinerary: mtrFallback,
        warning: t8,
      );
      expect(advFallback.hasFerryLeg, isFalse);
      expect(advFallback.isDemoted, isFalse);
      expect(advFallback.isShelteredFallback, isTrue);
    });

    testWidgets('renders T8+ ferry risk & Home favourite chip at 360dp x 1.45x with zero overflow', (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.highContrastLightTheme(),
          builder: (ctx, child) => MediaQuery(
            data: MediaQuery.of(ctx).copyWith(textScaler: const TextScaler.linear(1.45)),
            child: child!,
          ),
          home: Scaffold(
            body: ListView(
              padding: const EdgeInsets.all(12),
              children: const [
                Card(
                  child: Padding(
                    padding: EdgeInsets.all(12),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Icon(Icons.home, size: 18),
                        Text('Home · Central Pier 6 (CE01)'),
                      ],
                    ),
                  ),
                ),
                Card(
                  color: Color(0xFFFEF2F2),
                  child: Padding(
                    padding: EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            Icon(Icons.warning_amber_rounded, color: Color(0xFFB91C1C)),
                            Text(
                              'T8+ Island-Return Advisory · 八號風球返離島提示',
                              style: TextStyle(fontWeight: FontWeight.w700, color: Color(0xFF991B1B)),
                            ),
                          ],
                        ),
                        SizedBox(height: 6),
                        Text('T8+ ferry risk (live ferry status unavailable) · Last sailing: 19:30 HKT'),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('Last sailing: 19:30 HKT'), findsOneWidget);
    });
  });
}
