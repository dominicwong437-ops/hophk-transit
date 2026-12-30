import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/journey_router.dart';
import 'package:hophk_transit/routing/routing_graph.dart';
import 'package:hophk_transit/routing/routing_models.dart';
import 'package:hophk_transit/routing/walk_penalty.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  group('PLAN-12-FIX2 Item 1: End-to-end stop_elevation SQLite integration', () {
    test('loadStopElevationsSafely returns empty map when optional table is absent', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      try {
        final elevs = await loadStopElevationsSafely(db);
        expect(elevs, isEmpty);
      } finally {
        await db.close();
      }
    });

    test('in-memory SQLite stop_elevation -> loadStopElevationsSafely -> JourneyRouter increases egress duration', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      try {
        await db.execute(
          'CREATE TABLE stop_elevation (stop_uid TEXT PRIMARY KEY, elevation_m REAL NOT NULL)',
        );
        await db.insert('stop_elevation', {'stop_uid': 'KMB:START', 'elevation_m': 10.0});
        await db.insert('stop_elevation', {'stop_uid': 'KMB:8C6EF1266E4EE05B', 'elevation_m': 14.6});
        await db.insert('stop_elevation', {'stop_uid': 'KMB:F718BAC64885E69E', 'elevation_m': 46.9});

        final loadedElevs = await loadStopElevationsSafely(db);
        expect(loadedElevs['KMB:8C6EF1266E4EE05B'], closeTo(14.6, 0.01));
        expect(loadedElevs['KMB:F718BAC64885E69E'], closeTo(46.9, 0.01));

        final graph = RoutingGraph(
          stops: const [
            RoutingStop(
              stopUid: 'KMB:START',
              operatorCode: 'KMB',
              mode: 'bus',
              stopCode: 'START',
              nameEn: 'Start',
              nameZh: '起點',
              lat: 22.37050,
              lon: 114.12000,
            ),
            RoutingStop(
              stopUid: 'KMB:8C6EF1266E4EE05B',
              operatorCode: 'KMB',
              mode: 'bus',
              stopCode: 'CWL',
              nameEn: 'Cheung Wing Road',
              nameZh: '昌榮路',
              lat: 22.370532,
              lon: 114.134301,
            ),
            // Seeded stop at North Kwai Chung Market so the anchor resolves to 46.9m.
            RoutingStop(
              stopUid: 'KMB:F718BAC64885E69E',
              operatorCode: 'KMB',
              mode: 'bus',
              stopCode: 'NKC',
              nameEn: 'North Kwai Chung Market',
              nameZh: '北葵涌街市',
              lat: 22.370613,
              lon: 114.138854,
            ),
          ],
          routes: const [
            RoutingRoute(
              routeUid: 'KMB:TEST:O:1',
              operatorCode: 'KMB',
              mode: 'bus',
              routeCode: 'TEST',
              bound: 'O',
              svcType: '1',
              origEn: 'Start',
              destEn: 'Cheung Wing Road',
              origZh: '起點',
              destZh: '昌榮路',
            ),
          ],
          routeStops: const [
            RoutingRouteStop(routeUid: 'KMB:TEST:O:1', stopUid: 'KMB:START', seq: 1),
            RoutingRouteStop(routeUid: 'KMB:TEST:O:1', stopUid: 'KMB:8C6EF1266E4EE05B', seq: 2),
          ],
          fareStages: const [
            RoutingFareStage(
              routeUid: 'KMB:TEST:O:1',
              fromSeq: 1,
              toSeq: 2,
              dayType: 'DAILY',
              fareFullCents: 600,
            ),
          ],
        );

        final query = RoutingQuery(
          origin: VenueAnchor.centroid(
            id: 'orig:start',
            nameEn: 'Start',
            nameZh: '起點',
            lat: 22.37050,
            lon: 114.12000,
          ),
          // Anchor at North Kwai Chung Market coords (NOT directly on stop_uid).
          destination: VenueAnchor.centroid(
            id: 'dest:nkc',
            nameEn: 'NKC Market',
            nameZh: '北葵涌街市',
            lat: 22.37066,
            lon: 114.13875,
          ),
          departureTime: DateTime(2026, 12, 30, 9, 0),
        );

        final flatRes = JourneyRouter(graph).plan(query);
        final elevRes = JourneyRouter(graph, stopElevations: loadedElevs).plan(query);

        expect(flatRes.itineraries, isNotEmpty);
        expect(elevRes.itineraries, isNotEmpty);

        final flatEgress = flatRes.itineraries.first.legs.last as WalkLeg;
        final elevEgress = elevRes.itineraries.first.legs.last as WalkLeg;
        expect(elevEgress.durationSec, greaterThan(flatEgress.durationSec));
        expect(elevEgress.slopeFactor, greaterThan(1.0));
      } finally {
        await db.close();
      }
    });
  });

  group('PLAN-12-FIX2 Item 2: Anchor elevation golden assertions', () {
    test('昌榮路 -> 北葵涌街市 anchor egress: adult > flat, joyYou > adult, downhill > flat & < uphill', () {
      final graph = RoutingGraph(
        stops: const [
          RoutingStop(
            stopUid: 'KMB:ORIGIN',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: 'ORG',
            nameEn: 'Origin',
            nameZh: '起點',
            lat: 22.37050,
            lon: 114.12000,
          ),
          RoutingStop(
            stopUid: 'KMB:8C6EF1266E4EE05B',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: 'CWL',
            nameEn: 'Cheung Wing Road',
            nameZh: '昌榮路',
            lat: 22.370532,
            lon: 114.134301,
          ),
          RoutingStop(
            stopUid: 'KMB:F718BAC64885E69E',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: 'NKC',
            nameEn: 'North Kwai Chung Market',
            nameZh: '北葵涌街市',
            lat: 22.370613,
            lon: 114.138854,
          ),
        ],
        routes: const [
          RoutingRoute(
            routeUid: 'KMB:T1:O:1',
            operatorCode: 'KMB',
            mode: 'bus',
            routeCode: 'T1',
            bound: 'O',
            svcType: '1',
            origEn: 'Origin',
            destEn: 'CWL',
            origZh: '起點',
            destZh: '昌榮路',
          ),
        ],
        routeStops: const [
          RoutingRouteStop(routeUid: 'KMB:T1:O:1', stopUid: 'KMB:ORIGIN', seq: 1),
          RoutingRouteStop(routeUid: 'KMB:T1:O:1', stopUid: 'KMB:8C6EF1266E4EE05B', seq: 2),
        ],
        fareStages: const [
          RoutingFareStage(
            routeUid: 'KMB:T1:O:1',
            fromSeq: 1,
            toSeq: 2,
            dayType: 'DAILY',
            fareFullCents: 600,
          ),
        ],
      );

      const elevs = <String, double>{
        'KMB:ORIGIN': 10.0,
        'KMB:8C6EF1266E4EE05B': 14.6,
        'KMB:F718BAC64885E69E': 46.9,
      };

      final qUpAdult = RoutingQuery(
        origin: VenueAnchor.centroid(id: 'o:1', nameEn: 'O', nameZh: '起點', lat: 22.37050, lon: 114.12000),
        destination: VenueAnchor.centroid(id: 'd:nkc', nameEn: 'NKC', nameZh: '北葵涌街市', lat: 22.37066, lon: 114.13875),
        departureTime: DateTime(2026, 12, 30, 9, 0),
        fareProfile: FareProfile.adult,
      );
      final qUpJoy = RoutingQuery(
        origin: qUpAdult.origin,
        destination: qUpAdult.destination,
        departureTime: qUpAdult.departureTime,
        fareProfile: FareProfile.joyYou,
      );
      // Direct reverse walk from 北葵涌街市 (46.9m) downhill to 昌榮路 (14.6m).
      final qDownAdult = RoutingQuery(
        origin: VenueAnchor.centroid(id: 'o:nkc', nameEn: 'NKC', nameZh: '北葵涌街市', lat: 22.37066, lon: 114.13875),
        destination: VenueAnchor.centroid(id: 'd:cwl', nameEn: 'CWL', nameZh: '昌榮路', lat: 22.370532, lon: 114.134301),
        departureTime: DateTime(2026, 12, 30, 9, 0),
        fareProfile: FareProfile.adult,
      );

      final flatEgress = JourneyRouter(graph).plan(qUpAdult).itineraries.first.legs.last as WalkLeg;
      final adultUpEgress = JourneyRouter(graph, stopElevations: elevs).plan(qUpAdult).itineraries.first.legs.last as WalkLeg;
      final joyUpEgress = JourneyRouter(graph, stopElevations: elevs).plan(qUpJoy).itineraries.first.legs.last as WalkLeg;
      final adultDownWalk = JourneyRouter(graph, stopElevations: elevs).plan(qDownAdult).itineraries.first.legs.first as WalkLeg;

      expect(adultUpEgress.durationSec, greaterThan(flatEgress.durationSec));
      expect(joyUpEgress.durationSec, greaterThan(adultUpEgress.durationSec));
      expect(adultDownWalk.durationSec, greaterThan(flatEgress.durationSec));
      expect(adultDownWalk.durationSec, lessThan(adultUpEgress.durationSec));
    });
  });
}
