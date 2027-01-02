import 'dart:typed_data';

import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/map/ped_route_service.dart';
import 'package:hophk_transit/map/pedestrian_pathfinder.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/routing/walk_penalty.dart';
import 'package:hophk_transit/ui/widgets/walk_leg_map_sheet.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

Uint8List _buildSyntheticHpedRaw({
  required List<LatLng> nodes,
  required List<(int, int, int, int)> edges,
}) {
  final total = 16 + nodes.length * 8 + edges.length * 11;
  final buf = ByteData(total);
  buf.setUint8(0, 0x48);
  buf.setUint8(1, 0x50);
  buf.setUint8(2, 0x45);
  buf.setUint8(3, 0x44);
  buf.setUint16(4, 1, Endian.little);
  buf.setUint16(6, 0, Endian.little);
  buf.setUint32(8, nodes.length, Endian.little);
  buf.setUint32(12, edges.length, Endian.little);
  var pos = 16;
  for (final n in nodes) {
    buf.setInt32(pos, (n.latitude * 1e6).round(), Endian.little);
    buf.setInt32(pos + 4, (n.longitude * 1e6).round(), Endian.little);
    pos += 8;
  }
  for (final (u, v, lenM, flags) in edges) {
    buf.setUint32(pos, u, Endian.little);
    buf.setUint32(pos + 4, v, Endian.little);
    buf.setUint16(pos + 8, lenM, Endian.little);
    buf.setUint8(pos + 10, flags);
    pos += 11;
  }
  return buf.buffer.asUint8List();
}

void main() {
  const nodeA = LatLng(22.2810, 114.1580);
  const nodeB = LatLng(22.2810, 114.1590);
  const nodeC = LatLng(22.2820, 114.1590);
  const farPoint = LatLng(22.3500, 114.2500);

  group('HaversineWalkEstimator', () {
    test('matches legacy WalkModel across detour, speed, Tobler slope, weather, CSDI penalties, and cache', () {
      const cfg = RoutingConfig(
        walkSpeedMps: 1.0,
        badWeather: true,
        urbanDefault: true,
      );
      final penalties = {
        'A': const WalkPenaltyProfile(
          signalized: 1,
          stairs: 2,
          coveredFrac: 0.2,
        ),
      };
      final elevs = {'A': 10.0, 'C': 30.0};

      // Case 1: flat with CSDI crossing + vertical penalties + bad weather.
      final wmFlat = WalkModel(cfg, walkPenalties: penalties);
      final heFlat = HaversineWalkEstimator();
      final legacyFlat = wmFlat.estimate(
        fromId: 'A',
        fromLat: nodeA.latitude,
        fromLon: nodeA.longitude,
        toId: 'C',
        toLat: nodeC.latitude,
        toLon: nodeC.longitude,
      );
      final estFlat = heFlat.estimate(
        nodeA,
        nodeC,
        WalkContext(
          config: cfg,
          fromId: 'A',
          toId: 'C',
          walkPenalties: penalties,
        ),
      );
      expect(estFlat.source, WalkSource.haversine);
      expect(estFlat.distanceM, legacyFlat.effectiveMeters.round());
      expect(estFlat.durationSec, legacyFlat.durationSec);
      expect(estFlat.crossingPenaltySec, legacyFlat.crossingPenaltySec);
      expect(estFlat.verticalPenaltySec, legacyFlat.verticalPenaltySec);
      expect(estFlat.tags, containsAll(['traffic', 'stairs']));
      expect(estFlat.polyline, [nodeA, nodeC]);

      // Cache hit check.
      heFlat.estimate(
        nodeA,
        nodeC,
        WalkContext(
          config: cfg,
          fromId: 'A',
          toId: 'C',
          walkPenalties: penalties,
        ),
      );
      expect(heFlat.cacheMisses, 1);
      expect(heFlat.cacheHits, 1);

      // Case 2: elevation slope triggers Tobler uphill vs downhill and double-counting guard.
      final wmSlope = WalkModel(
        cfg,
        walkPenalties: penalties,
        stopElevations: elevs,
      );
      final legacyUp = wmSlope.estimate(
        fromId: 'A',
        fromLat: nodeA.latitude,
        fromLon: nodeA.longitude,
        toId: 'C',
        toLat: nodeC.latitude,
        toLon: nodeC.longitude,
      );
      final legacyDown = wmSlope.estimate(
        fromId: 'C',
        fromLat: nodeC.latitude,
        fromLon: nodeC.longitude,
        toId: 'A',
        toLat: nodeA.latitude,
        toLon: nodeA.longitude,
      );
      final estUp = heFlat.estimate(
        nodeA,
        nodeC,
        WalkContext(
          config: cfg,
          fromId: 'A',
          toId: 'C',
          walkPenalties: penalties,
          stopElevations: elevs,
        ),
      );
      final estDown = heFlat.estimate(
        nodeC,
        nodeA,
        WalkContext(
          config: cfg,
          fromId: 'C',
          toId: 'A',
          walkPenalties: penalties,
          stopElevations: elevs,
        ),
      );
      expect(estUp.durationSec, legacyUp.durationSec);
      expect(estUp.verticalPenaltySec, 0); // double-counting guard
      expect(estDown.durationSec, legacyDown.durationSec);
      expect(estUp.durationSec, greaterThan(estDown.durationSec));
      expect(estUp.tags, contains('slope'));
    });
  });

  group('PedGraphWalkEstimator', () {
    test('returns pedGraph polyline, Tobler slope time, facility tags, and haversine fallback', () {
      final pf = PedestrianPathfinder.fromRawBytes(
        _buildSyntheticHpedRaw(
          nodes: const [nodeA, nodeB, nodeC],
          edges: const [(0, 1, 103, 0), (1, 2, 111, 0)],
        ),
      );
      final estimator = PedGraphWalkEstimator(pathfinder: pf);
      final ctxUp = WalkContext(
        fromId: 'S_A',
        toId: 'S_C',
        walkPenalties: const {
          'S_A': WalkPenaltyProfile(signalized: 1, stairs: 1),
        },
        stopElevations: const {'S_A': 0.0, 'S_C': 40.0},
      );
      final ctxDown = WalkContext(
        fromId: 'S_C',
        toId: 'S_A',
        walkPenalties: const {
          'S_A': WalkPenaltyProfile(signalized: 1, stairs: 1),
        },
        stopElevations: const {'S_A': 0.0, 'S_C': 40.0},
      );

      final up = estimator.estimate(nodeA, nodeC, ctxUp);
      final down = estimator.estimate(nodeC, nodeA, ctxDown);
      expect(up.source, WalkSource.pedGraph);
      expect(up.distanceM, closeTo(214, 1));
      expect(up.polyline?.length, 3);
      expect(up.durationSec, greaterThan(down.durationSec));
      expect(up.tags, containsAll(['traffic', 'stairs', 'slope']));

      // Out-of-snap-radius falls back to haversine.
      final fb = estimator.estimate(nodeA, farPoint, const WalkContext());
      expect(fb.source, WalkSource.haversine);
      expect(fb.polyline?.length, 2);

      // Absent pathfinder delegates directly to haversine.
      final noPf = PedGraphWalkEstimator(pathfinder: null).estimate(
        nodeA,
        nodeC,
        const WalkContext(),
      );
      expect(noPf.source, WalkSource.haversine);
    });
  });

  group('JourneyRouter two-stage PedGraph refinement', () {
    test('attaches WalkResult to outdoor WalkLeg and keeps evaluator invariants exact', () {
      final pf = PedestrianPathfinder.fromRawBytes(
        _buildSyntheticHpedRaw(
          nodes: const [nodeA, nodeB, nodeC],
          edges: const [(0, 1, 103, 0), (1, 2, 111, 0)],
        ),
      );
      final stopA = RoutingStop(
        stopUid: 'STOP:A',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'A',
        nameEn: 'Stop A',
        nameZh: '站A',
        lat: nodeA.latitude,
        lon: nodeA.longitude,
      );
      final stopC = RoutingStop(
        stopUid: 'STOP:C',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'C',
        nameEn: 'Stop C',
        nameZh: '站C',
        lat: nodeC.latitude,
        lon: nodeC.longitude,
      );
      final graph = RoutingGraph(
        stops: [stopA, stopC],
        routes: const [],
        routeStops: const [],
      );
      final query = RoutingQuery(
        origin: VenueAnchor.centroid(
          id: 'orig',
          nameEn: 'Origin',
          nameZh: '起點',
          lat: nodeA.latitude,
          lon: nodeA.longitude,
        ),
        destination: VenueAnchor.centroid(
          id: 'dest',
          nameEn: 'Dest',
          nameZh: '終點',
          lat: nodeC.latitude,
          lon: nodeC.longitude,
        ),
        departureTime: DateTime(2026, 12, 28, 10, 0),
      );

      final result = JourneyRouter(
        graph,
        walkEstimator: PedGraphWalkEstimator(pathfinder: pf),
      ).plan(query);

      expect(result.itineraries, isNotEmpty);
      final direct = result.itineraries.first;
      expect(direct.legs.single, isA<WalkLeg>());
      final wLeg = direct.legs.single as WalkLeg;
      expect(wLeg.walkResult, isNotNull);
      expect(wLeg.walkResult!.source, WalkSource.pedGraph);
      expect(wLeg.walkResult!.polyline?.length, 3);
      expect(wLeg.distanceMeters.round(), wLeg.walkResult!.distanceM);
      expect(wLeg.durationSec, wLeg.walkResult!.durationSec);
      expect(direct.totalTimeSec, wLeg.durationSec);
      expect(wLeg.distanceSource, WalkDistanceSource.verified);
    });
  });

  group('WalkLegMapScreen unified WalkResult rendering', () {
    testWidgets(
      'renders pedGraph WalkResult directly without calling PedRouteService or showing 示意步行方向',
      (tester) async {
        var httpCalls = 0;
        final spySvc = PedRouteService(
          httpClient: MockClient((_) async {
            httpCalls++;
            return http.Response('unexpected', 500);
          }),
        );
        const supplied = WalkResult(
          distanceM: 214,
          durationSec: 180,
          polyline: [nodeA, nodeB, nodeC],
          source: WalkSource.pedGraph,
          tags: {'stairs'},
        );

        await tester.pumpWidget(
          MaterialApp(
            home: WalkLegMapScreen(
              fromLabel: '起點',
              toLabel: '終點',
              start: nodeA,
              end: nodeC,
              durationMinutes: 99, // overridden by walkResult.durationSec (3 min)
              distanceMeters: 999, // overridden by walkResult.distanceM (214 m)
              pedRouteService: spySvc,
              walkResult: supplied,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(httpCalls, 0);
        expect(find.text('約 3 分鐘 · 約 214 米'), findsOneWidget);
        expect(find.text(kWalkLegActualFootpathLabel), findsOneWidget);
        expect(find.text(kWalkLegSchematicLabel), findsNothing);
        final poly = tester
            .widget<PolylineLayer>(
              find.byKey(const Key('walk_leg_polyline_layer')),
            )
            .polylines
            .first;
        expect(poly.points, supplied.polyline);
      },
    );

    testWidgets(
      'shows 示意步行方向 only for haversine source and triggers PedRoute fallback when offline graph absent',
      (tester) async {
        var httpCalls = 0;
        final failSvc = PedRouteService(
          httpClient: MockClient((_) async {
            httpCalls++;
            return http.Response('offline', 503);
          }),
        );
        const haversineResult = WalkResult(
          distanceM: 180,
          durationSec: 150,
          polyline: [nodeA, nodeC],
          source: WalkSource.haversine,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: WalkLegMapScreen(
              fromLabel: '起點',
              toLabel: '終點',
              start: nodeA,
              end: nodeC,
              durationMinutes: 3,
              distanceMeters: 180,
              pedRouteService: failSvc,
              walkResult: haversineResult,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(httpCalls, 1);
        expect(find.text(kWalkLegSchematicLabel), findsOneWidget);
        expect(find.text(kWalkLegActualFootpathLabel), findsNothing);
      },
    );
  });
}
