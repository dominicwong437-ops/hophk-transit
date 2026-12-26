// T16 offline tests:
// - HK1980 Grid -> WGS84 golden landmark conversion vs live DPO ALS references (<5m)
// - LandsD Location Search & DPO ALS fixture parsing (valid, empty, invalid, out-of-HK, malformed)
// - PlaceSearchService: LandsD HTTP 500 zero-match quirk, dedupe, bounded LRU cache,
//   minQueryLength, debounce (>=300ms) + seq-guard, privacy (query text only), offline fallback
// - Offline widget tests: unified picker in JourneyPlannerScreen (VenueAnchor) & NearbyMapScreen
//   jump-to-place + marker + attribution (zero live HTTP)

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/places/hk1980_converter.dart';
import 'package:hophk_transit/places/place_models.dart';
import 'package:hophk_transit/places/place_search_service.dart';
import 'package:hophk_transit/routing/walk_model.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/nearby_map_screen.dart';
import 'package:hophk_transit/ui/theme.dart';

const String _sampleLandsdJson = '''
[
  {
    "nameEN": "IFC MALL",
    "nameZH": "國際金融中心商場",
    "addressEN": "8 FINANCE STREET",
    "addressZH": "金融街8號",
    "districtEN": "Central and Western District",
    "districtZH": "中西區",
    "x": 834325.0,
    "y": 816207.0
  },
  {
    "nameEN": "BAD COORD",
    "nameZH": "無效座標",
    "addressEN": "",
    "addressZH": "",
    "districtEN": "",
    "districtZH": "",
    "x": 100.0,
    "y": 200.0
  },
  {
    "nameEN": "NAN COORD",
    "nameZH": "空座標",
    "addressEN": "",
    "addressZH": "",
    "districtEN": "",
    "districtZH": "",
    "x": null,
    "y": 816000.0
  }
]
''';

const String _sampleAlsJson = '''
{
  "RequestAddress": {"AddressLine": ["IFC"]},
  "SuggestedAddress": [
    {
      "Address": {
        "PremisesAddress": {
          "EngPremisesAddress": {
            "BuildingName": "IFC MALL",
            "EngEstate": {"EstateName": "INTERNATIONAL FINANCE CENTRE"},
            "EngStreet": {"StreetName": "HARBOUR VIEW STREET", "BuildingNoFrom": "1"},
            "EngDistrict": {"DcDistrict": "CENTRAL & WESTERN DISTRICT"},
            "Region": "HK"
          },
          "ChiPremisesAddress": {
            "Region": "香港",
            "ChiDistrict": {"DcDistrict": "中西區"},
            "ChiStreet": {"StreetName": "港景街", "BuildingNoFrom": "1"},
            "ChiEstate": {"EstateName": "國際金融中心"},
            "BuildingName": "國際金融中心商場"
          },
          "GeoAddress": "3432516207T20050430",
          "GeospatialInformation": {
            "Northing": "816207",
            "Easting": "834325",
            "Latitude": "22.28475",
            "Longitude": "114.15802"
          }
        }
      },
      "ValidationInformation": {"Score": 75.0}
    },
    {
      "Address": {
        "PremisesAddress": {
          "EngPremisesAddress": {
            "BuildingName": "FALLBACK HK1980 TOWER",
            "EngDistrict": {"DcDistrict": "SOUTHERN DISTRICT"}
          },
          "ChiPremisesAddress": {
            "BuildingName": "備援座標大廈",
            "ChiDistrict": {"DcDistrict": "南區"}
          },
          "GeoAddress": "3603211884T20101011",
          "GeospatialInformation": {
            "Northing": "811884",
            "Easting": "836032",
            "Latitude": "99.0",
            "Longitude": "114.17458"
          }
        }
      },
      "ValidationInformation": {"Score": 55.0}
    },
    {
      "Address": {
        "PremisesAddress": {
          "EngPremisesAddress": {"BuildingName": "INVALID BOTH"},
          "GeospatialInformation": {"Northing": "1", "Easting": "1", "Latitude": "bad", "Longitude": "bad"}
        }
      }
    }
  ]
}
''';

class _OfflineTileProvider extends TileProvider {
  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    return MemoryImage(TileProvider.transparentImage);
  }
}

Future<void> _settle(WidgetTester tester, {int ticks = 8}) async {
  for (var i = 0; i < ticks; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 60));
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  group('Hk1980Converter golden tests', () {
    test('Converts 4 live DPO ALS HK1980/WGS84 landmarks within 5m tolerance', () {
      const golden = [
        ('IFC Mall', 816207.0, 834325.0, 22.28475, 114.15802),
        ('Ocean Park', 811884.0, 836032.0, 22.24571, 114.17458),
        ('Prudential Tower (Harbour City)', 817750.0, 835336.0, 22.29868, 114.16783),
        ('HK Cultural Centre', 817222.0, 835606.0, 22.29392, 114.17045),
      ];
      for (final (name, n, e, gLat, gLon) in golden) {
        final conv = Hk1980Converter.toWgs84(northing: n, easting: e);
        expect(conv, isNotNull, reason: name);
        final err = haversineMeters(conv!.lat, conv.lon, gLat, gLon);
        expect(err, lessThan(5.0), reason: '$name err=${err.toStringAsFixed(2)}m');
      }
    });

    test('Rejects non-finite and out-of-HK coordinates', () {
      expect(Hk1980Converter.toWgs84(northing: double.nan, easting: 834325), isNull);
      expect(Hk1980Converter.toWgs84(northing: 100, easting: 200), isNull);
      expect(Hk1980Converter.isWithinHongKongBounds(0.0, 0.0), isFalse);
      expect(Hk1980Converter.isWithinHongKongBounds(22.28, 114.16), isTrue);
    });
  });

  group('PlaceSearchService parsers & resilience', () {
    test('LandsD parser drops invalid/out-of-HK rows and handles malformed JSON', () {
      final parsed = PlaceSearchService.parseLandsdJson(_sampleLandsdJson);
      expect(parsed.length, equals(1));
      expect(parsed.single.nameEn, equals('IFC MALL'));
      expect(parsed.single.sourceId, equals('landsd_location_search'));
      expect(parsed.single.lat, closeTo(22.28475, 0.0005));
      expect(PlaceSearchService.parseLandsdJson('not json'), isEmpty);
      expect(PlaceSearchService.parseLandsdJson('{"error":"bad"}'), isEmpty);
    });

    test('ALS parser prefers WGS84, falls back to HK1980, and handles empty/malformed JSON', () {
      final parsed = PlaceSearchService.parseAlsJson(_sampleAlsJson);
      expect(parsed.length, equals(2));
      expect(parsed[0].nameEn, equals('IFC MALL'));
      expect(parsed[0].lat, equals(22.28475));
      expect(parsed[0].lon, equals(114.15802));
      expect(parsed[1].nameEn, equals('FALLBACK HK1980 TOWER'));
      expect(parsed[1].lat, closeTo(22.24571, 0.0005));
      expect(
        PlaceSearchService.parseAlsJson('{"RequestAddress":{"AddressLine":["none"]}}'),
        isEmpty,
      );
      expect(PlaceSearchService.parseAlsJson('{broken'), isEmpty);
    });

    test('Deduplicates, caches with bounded LRU, enforces min length, and sends query text only', () async {
      final requestedUris = <Uri>[];
      final client = MockClient((req) async {
        requestedUris.add(req.url);
        if (req.url.host == 'www.map.gov.hk') {
          return http.Response.bytes(utf8.encode(_sampleLandsdJson), 200);
        }
        return http.Response.bytes(utf8.encode(_sampleAlsJson), 200);
      });
      final svc = PlaceSearchService(httpClient: client, maxCacheEntries: 2);
      addTearDown(svc.dispose);

      // Too short -> zero HTTP calls.
      final tooShort = await svc.search('a');
      expect(tooShort.status, equals(PlaceSearchStatus.tooShort));
      expect(requestedUris, isEmpty);

      // First query hits both endpoints; privacy: only query params q (and n for ALS).
      final res1 = await svc.search('IFC');
      expect(res1.status, equals(PlaceSearchStatus.ok));
      expect(res1.fromCache, isFalse);
      // IFC MALL appears in both LandsD & ALS and is deduplicated to 1 entry (+ fallback tower).
      expect(res1.results.where((r) => r.nameEn == 'IFC MALL').length, equals(1));
      expect(res1.results.length, equals(2));
      expect(requestedUris.length, equals(2));
      for (final uri in requestedUris) {
        final keys = uri.queryParameters.keys.toSet();
        expect(keys.every((k) => k == 'q' || k == 'n'), isTrue);
      }

      // Repeat query hits LRU cache (no extra HTTP calls).
      final res2 = await svc.search(' ifc ');
      expect(res2.fromCache, isTrue);
      expect(requestedUris.length, equals(2));

      // Fill beyond maxCacheEntries=2 -> oldest evicted, bounded at 2.
      await svc.search('Central');
      await svc.search('Admiralty');
      expect(svc.cacheSize, equals(2));
    });

    test('Handles LandsD HTTP 500 zero-match quirk and offline/error degradation cleanly', () async {
      final zeroMatchClient = MockClient((req) async {
        if (req.url.host == 'www.map.gov.hk') {
          return http.Response('{"status":500,"error":"Internal Server Error"}', 500);
        }
        return http.Response('{"RequestAddress":{"AddressLine":["nope"]}}', 200);
      });
      final zeroSvc = PlaceSearchService(httpClient: zeroMatchClient);
      addTearDown(zeroSvc.dispose);
      final emptyRes = await zeroSvc.search('NONEXISTENT999');
      expect(emptyRes.status, equals(PlaceSearchStatus.empty));
      expect(emptyRes.results, isEmpty);

      // Both offline -> offlineOrError, never throws.
      final offlineClient = MockClient((_) async => throw const SocketException('offline'));
      final offlineSvc = PlaceSearchService(httpClient: offlineClient);
      addTearDown(offlineSvc.dispose);
      final offRes = await offlineSvc.search('IFC');
      expect(offRes.status, equals(PlaceSearchStatus.offlineOrError));
      expect(offRes.results, isEmpty);

      // One endpoint down, other healthy -> partial ok results.
      final partialClient = MockClient((req) async {
        if (req.url.host == 'www.map.gov.hk') {
          throw const SocketException('down');
        }
        return http.Response.bytes(utf8.encode(_sampleAlsJson), 200);
      });
      final partialSvc = PlaceSearchService(httpClient: partialClient);
      addTearDown(partialSvc.dispose);
      final partialRes = await partialSvc.search('IFC');
      expect(partialRes.status, equals(PlaceSearchStatus.ok));
      expect(partialRes.results, isNotEmpty);
    });

    test('Debounce (>=300ms) and sequence guard suppress superseded stale responses', () async {
      final completers = <String, Completer<http.Response>>{};
      final client = MockClient((req) {
        final q = req.url.queryParameters['q'] ?? '';
        final c = completers.putIfAbsent(q, () => Completer<http.Response>());
        return c.future;
      });
      final svc = PlaceSearchService(
        httpClient: client,
        debounceDuration: const Duration(milliseconds: 320),
        enableLandsd: false,
      );
      addTearDown(svc.dispose);

      final received = <String>[];
      // First query scheduled, then superseded before debounce fires.
      svc.scheduleSearch('STALE', onResult: (r) => received.add('STALE:${r.status.name}'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      svc.scheduleSearch('FRESH', onResult: (r) => received.add('FRESH:${r.results.length}'));

      // Wait for debounce of FRESH.
      await Future<void>.delayed(const Duration(milliseconds: 380));
      expect(completers.containsKey('STALE'), isFalse);
      expect(completers.containsKey('FRESH'), isTrue);

      completers['FRESH']!.complete(http.Response.bytes(utf8.encode(_sampleAlsJson), 200));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(received, equals(['FRESH:2']));
    });
  });

  group('Unified picker & map place handoff offline widget tests', () {
    late Directory tempDir;
    late DatabaseManager dbManager;
    late TransitRepository repo;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('hophk_t16_ui_');
      final seedBytes = File('assets/seed/hophk_seed.db').readAsBytesSync();
      dbManager = DatabaseManager(
        dbFactory: databaseFactoryFfi,
        rootDirectory: tempDir,
        seedBytesLoader: () async => seedBytes,
      );
      await dbManager.initialize();
      repo = TransitRepository(dbManager);
    });

    tearDown(() async {
      await dbManager.close();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    testWidgets('JourneyPlannerScreen unified picker shows attribution, selects Place as VenueAnchor, and degrades offline', (tester) async {
      tester.view.physicalSize = const Size(412, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final placeSvc = PlaceSearchService(
        httpClient: MockClient((req) async {
          if (req.url.host == 'www.map.gov.hk') {
            return http.Response.bytes(utf8.encode(_sampleLandsdJson), 200);
          }
          return http.Response.bytes(utf8.encode(_sampleAlsJson), 200);
        }),
        debounceDuration: const Duration(milliseconds: 300),
      );
      addTearDown(placeSvc.dispose);
      final etaCoord = EtaCoordinator(httpClient: MockClient((_) async => http.Response('err', 500)));
      addTearDown(etaCoord.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: JourneyPlannerScreen(
            databaseManager: dbManager,
            repository: repo,
            etaCoordinator: etaCoord,
            placeSearchService: placeSvc,
            enableEtaEnrichment: false,
          ),
        ),
      );
      await _settle(tester, ticks: 3);

      await tester.tap(find.byKey(const Key('planner_origin_field')));
      await _settle(tester, ticks: 4);
      expect(find.byKey(const Key('picker_stops_section_header')), findsOneWidget);
      expect(find.byKey(const Key('picker_places_attribution')), findsOneWidget);

      await tester.enterText(find.byKey(const Key('stop_picker_search_field')), 'IFC');
      await tester.pump(const Duration(milliseconds: 420));
      await _settle(tester, ticks: 5);

      expect(find.byKey(const Key('picker_places_section_header')), findsOneWidget);
      final ifcTile = find.byKey(const Key('picker_place_tile_als:3432516207T20050430'));
      await tester.ensureVisible(ifcTile);
      await tester.tap(ifcTile);
      await _settle(tester, ticks: 4);

      expect(
        find.descendant(
          of: find.byKey(const Key('planner_origin_field')),
          matching: find.textContaining('IFC MALL'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('Origin · Place (DPO ALS)'), findsOneWidget);
    });

    testWidgets('Unified picker shows offline notice while local transit stops remain selectable', (tester) async {
      tester.view.physicalSize = const Size(412, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final offlinePlaceSvc = PlaceSearchService(
        httpClient: MockClient((_) async => throw const SocketException('offline')),
        debounceDuration: const Duration(milliseconds: 300),
      );
      addTearDown(offlinePlaceSvc.dispose);
      final etaCoord = EtaCoordinator(httpClient: MockClient((_) async => http.Response('err', 500)));
      addTearDown(etaCoord.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: JourneyPlannerScreen(
            databaseManager: dbManager,
            repository: repo,
            etaCoordinator: etaCoord,
            placeSearchService: offlinePlaceSvc,
            enableEtaEnrichment: false,
          ),
        ),
      );
      await _settle(tester, ticks: 3);

      await tester.tap(find.byKey(const Key('planner_origin_field')));
      await _settle(tester, ticks: 4);
      await tester.enterText(find.byKey(const Key('stop_picker_search_field')), 'Central');
      await tester.pump(const Duration(milliseconds: 420));
      await _settle(tester, ticks: 5);

      expect(find.byKey(const Key('picker_places_offline_notice')), findsOneWidget);
      // Local offline stop stays fully selectable even when place search is offline!
      final mtrCen = find.byKey(const Key('picker_stop_tile_MTR:CEN'));
      await tester.ensureVisible(mtrCen);
      await tester.tap(mtrCen);
      await _settle(tester, ticks: 4);
      expect(
        find.descendant(
          of: find.byKey(const Key('planner_origin_field')),
          matching: find.textContaining('Central'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('NearbyMapScreen search jumps to selected Place, shows PLACE marker, sheet, and fires Set Origin callback', (tester) async {
      tester.view.physicalSize = const Size(412, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final placeSvc = PlaceSearchService(
        httpClient: MockClient((req) async {
          if (req.url.host == 'www.map.gov.hk') {
            return http.Response.bytes(utf8.encode(_sampleLandsdJson), 200);
          }
          return http.Response.bytes(utf8.encode(_sampleAlsJson), 200);
        }),
        debounceDuration: const Duration(milliseconds: 300),
      );
      addTearDown(placeSvc.dispose);
      final etaCoord = EtaCoordinator(httpClient: MockClient((_) async => http.Response('err', 500)));
      addTearDown(etaCoord.dispose);

      PlaceResult? handedOffOrigin;
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: NearbyMapScreen(
            repository: repo,
            etaCoordinator: etaCoord,
            placeSearchService: placeSvc,
            tileProvider: _OfflineTileProvider(),
            initialCenter: const LatLng(22.2820, 114.1588),
            initialZoom: 14.0,
            onSetPlannerOrigin: (_) {},
            onSetPlannerDestination: (_) {},
            onSetPlannerOriginPlace: (p) => handedOffOrigin = p,
            onSetPlannerDestinationPlace: (_) {},
          ),
        ),
      );
      await _settle(tester, ticks: 4);

      await tester.tap(find.byKey(const Key('nearby_search_button')));
      await _settle(tester, ticks: 4);
      await tester.enterText(find.byKey(const Key('stop_picker_search_field')), 'IFC');
      await tester.pump(const Duration(milliseconds: 420));
      await _settle(tester, ticks: 5);

      final ifcTile = find.byKey(const Key('picker_place_tile_als:3432516207T20050430'));
      await tester.ensureVisible(ifcTile);
      await tester.tap(ifcTile);
      await _settle(tester, ticks: 5);

      // Place detail sheet opens with Set Origin button and attribution.
      expect(find.byKey(const Key('nearby_place_set_origin')), findsOneWidget);
      await tester.tap(find.byKey(const Key('nearby_place_set_origin')));
      await _settle(tester, ticks: 4);
      expect(handedOffOrigin?.nameEn, equals('IFC MALL'));
      expect(find.byKey(const Key('nearby_selected_place_marker')), findsOneWidget);
    });
  });
}
