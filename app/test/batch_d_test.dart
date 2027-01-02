import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/map/location_provider.dart';
import 'package:hophk_transit/map/offline_pmtiles_theme.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/timeline_formatters.dart';
import 'package:latlong2/latlong.dart';

class _FakeLocationProvider implements LocationProvider {
  _FakeLocationProvider(this.result);
  final LocationResult result;

  @override
  Future<LocationResult> requestCurrentPosition() async => result;
}

class _SpyRepository extends Fake implements TransitRepository {
  final List<LatLng> searchedCenters = [];

  @override
  Future<List<NearbyStopInfo>> findNearbyStops({
    required double lat,
    required double lon,
    double radiusMeters = 500,
    int limit = 20,
    String? modeFilter,
    bool includeRoutes = false,
    bool excludeTerminating = false,
  }) async {
    searchedCenters.add(LatLng(lat, lon));
    return const [];
  }
}

void main() {
  group('Batch D Item 1: GMB region prefix stripping', () {
    test('strips HKI-, HK-, NT-, KLN- for GMB display-only', () {
      expect(stripGmbRegionPrefix('GMB', 'HKI-1'), '1');
      expect(stripGmbRegionPrefix('GMB', 'HK-10'), '10');
      expect(stripGmbRegionPrefix('GMB', 'NT-45'), '45');
      expect(stripGmbRegionPrefix('GMB', 'KLN-2'), '2');
      expect(stripGmbRegionPrefix('gmb', 'hki-22S'), '22S');
      expect(
        formatTransitBadgeLabel(operatorCode: 'GMB', routeCode: 'HKI-1'),
        '1',
      );
      expect(stripGmbRegionPrefix('KMB', 'NT-45'), 'NT-45');
      expect(stripGmbRegionPrefix('CTB', 'HKI-1'), 'HKI-1');
    });
  });

  group('Batch D Item 2: Operator prefix stripping on stop names', () {
    test('strips all audited [OPERATOR] prefixes and keeps other brackets', () {
      const operators = [
        'CTB',
        'KMB',
        'NWFB',
        'LWB',
        'NLB',
        'GMB',
        'MTR',
        'AEL',
        'LRT',
        'TRAM',
        'FERRY',
      ];
      for (final op in operators) {
        expect(stripOperatorPrefix('[$op] 歷山大廈'), '歷山大廈');
        expect(stripConcessionParenthetical('[$op] 歷山大廈'), '歷山大廈');
      }
      expect(
        stripConcessionParenthetical('[CTB] 中環 (持有樂悠卡可享優惠)'),
        '中環',
      );
      expect(stripOperatorPrefix('[出口A] 歷山大廈'), '[出口A] 歷山大廈');
      expect(stripOperatorPrefix('歷山大廈 [總站]'), '歷山大廈 [總站]');
    });
  });

  group('Batch D Item 3: High-zoom building & landmark labels in light basemap', () {
    test('buildings_labels & landmarks_pois_labels configured for z16+ zh-Hant collision ON', () {
      final style = buildHopHkLightStyleJson();
      final layers =
          (style['layers'] as List<Object?>).cast<Map<String, Object?>>();
      for (final spec in [
        ('buildings_labels', 'buildings'),
        ('landmarks_pois_labels', 'pois'),
      ]) {
        final layer = layers.firstWhere((l) => l['id'] == spec.$1);
        expect(layer['type'], 'symbol');
        expect(layer['source-layer'], spec.$2);
        expect(layer['minzoom'] as int, greaterThanOrEqualTo(15));
        final layout = layer['layout'] as Map<String, Object?>;
        expect(layout['text-allow-overlap'], isFalse);
        expect(layout['text-rotation-alignment'], 'viewport');
        expect(layout['text-field'].toString(), contains('name:zh-Hant'));
        final paint = layer['paint'] as Map<String, Object?>;
        expect(paint['text-halo-blur'], 0);
      }
    });
  });

  group('Batch D Items 4 & 5: Search this area & map markers', () {
    setUp(() {
      HomeMapFirstScreen.lastViewedCenter = const LatLng(22.2819, 114.1589);
    });

    testWidgets(
      '搜尋此區域 hidden initially, shown on pan, refreshes & hides on tap, shows search-centre marker',
      (tester) async {
        final repo = _SpyRepository();
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: HomeMapFirstScreen(
                repository: repo,
                etaCoordinator: EtaCoordinator(),
                onOpenSearch: () {},
                onOpenSettings: () {},
                onOpenOfflineMap: () {},
                locationProvider: _FakeLocationProvider(
                  const LocationResult(
                    status: LocationOutcomeStatus.error,
                    message: 'unavailable',
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(
          find.byKey(const Key('home_search_this_area_button')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('home_search_center_marker')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('home_user_location_dot')),
          findsNothing,
        );

        final mapWidget = tester.widget<FlutterMap>(
          find.byKey(const Key('home_map_first_flutter_map')),
        );
        const pannedCenter = LatLng(22.2900, 114.1700);
        mapWidget.mapController!.move(pannedCenter, 15.0);
        await tester.pump();

        expect(
          find.byKey(const Key('home_search_this_area_button')),
          findsOneWidget,
        );
        expect(find.text('搜尋此區域'), findsOneWidget);
        final crosshairCenter = tester.getCenter(
          find.byKey(const Key('home_pan_crosshair')),
        );
        final expectedSearchLatLng =
            mapWidget.mapController!.camera.screenOffsetToLatLng(crosshairCenter);

        await tester.tap(find.byKey(const Key('home_search_this_area_button')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(
          find.byKey(const Key('home_search_this_area_button')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('home_search_center_marker')),
          findsOneWidget,
        );
        expect(repo.searchedCenters.length, greaterThanOrEqualTo(2));
        expect(
          repo.searchedCenters.last.latitude,
          closeTo(expectedSearchLatLng.latitude, 1e-4),
        );
      },
    );

    testWidgets(
      'user location dot renders after locate succeeds',
      (tester) async {
        final repo = _SpyRepository();
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: HomeMapFirstScreen(
                repository: repo,
                etaCoordinator: EtaCoordinator(),
                onOpenSearch: () {},
                onOpenSettings: () {},
                onOpenOfflineMap: () {},
                locationProvider: _FakeLocationProvider(
                  const LocationResult(
                    status: LocationOutcomeStatus.granted,
                    lat: 22.2819,
                    lon: 114.1589,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.tap(find.byKey(const Key('home_map_locate_button')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(
          find.byKey(const Key('home_user_location_dot')),
          findsOneWidget,
        );
      },
    );
  });
}
