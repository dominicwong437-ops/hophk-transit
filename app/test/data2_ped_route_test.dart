import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/map/ped_route_service.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/walk_leg_map_sheet.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

String _pedRouteJson(List<List<double>> lonLatPath) => jsonEncode({
      'routes': {
        'features': [
          {
            'geometry': {
              'paths': [lonLatPath],
            },
          },
        ],
      },
    });

void main() {
  const start = LatLng(22.2819, 114.1581);
  const end = LatLng(22.2830, 114.1595); // ~190m NE

  group('DATA-2: PedRouteService parsing, anomaly guard, cache & serialization', () {
    test('parses valid outSR=4326 ArcGIS NAServer response and rejects malformed/out-of-HK', () {
      final ok = PedRouteService.parsePedRouteResponse(
        _pedRouteJson([
          [114.1581, 22.2819],
          [114.1588, 22.2825],
          [114.1595, 22.2830],
        ]),
      );
      expect(ok, isNotNull);
      expect(ok!.length, 3);
      expect(ok.first.latitude, closeTo(22.2819, 1e-6));
      expect(ok.last.longitude, closeTo(114.1595, 1e-6));

      expect(PedRouteService.parsePedRouteResponse('not json'), isNull);
      expect(PedRouteService.parsePedRouteResponse('{"error":{"code":400}}'), isNull);
      // Out of Hong Kong bounds must be rejected.
      expect(
        PedRouteService.parsePedRouteResponse(
          _pedRouteJson([
            [139.7671, 35.6812],
            [139.7680, 35.6820],
          ]),
        ),
        isNull,
      );
    });

    test('anomaly guard rejects wildly divergent walk geometry', () {
      // Expected 200m: maxAllowed = max(200*6, 200+1200) = 1400m.
      // 20m is too short, 1200m hilly detour is allowed, 1500m is too long, 260m is valid.
      expect(
        PedRouteService.checkAnomaly(actualMeters: 20, expectedDistanceMeters: 200),
        isNotNull,
      );
      expect(
        PedRouteService.checkAnomaly(actualMeters: 1200, expectedDistanceMeters: 200),
        isNull,
      );
      expect(
        PedRouteService.checkAnomaly(actualMeters: 1500, expectedDistanceMeters: 200),
        isNotNull,
      );
      expect(
        PedRouteService.checkAnomaly(actualMeters: 260, expectedDistanceMeters: 200),
        isNull,
      );
    });

    test('caches positive result on disk LRU and negative-caches HTTP failure', () async {
      final tmpDir = await Directory.systemTemp.createTemp('ped_route_cache_test');
      addTearDown(() => tmpDir.delete(recursive: true));
      final cacheFile = File('${tmpDir.path}/ped_cache.json');

      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        expect(req.url.queryParameters['outSR'], '4326');
        return http.Response(
          _pedRouteJson([
            [114.1581, 22.2819],
            [114.1587, 22.2826],
            [114.1595, 22.2830],
          ]),
          200,
        );
      });

      final svc = PedRouteService(httpClient: client, cacheFile: cacheFile);
      final r1 = await svc.fetchRoute(start, end, expectedDistanceMeters: 220);
      expect(r1.fromPedRoute, isTrue);
      expect(r1.fromCache, isFalse);
      expect(r1.path.isActualFootpath, isTrue);
      expect(calls, 1);
      expect(await cacheFile.exists(), isTrue);

      // Second fetch must hit memory cache without calling HTTP again.
      final r2 = await svc.fetchRoute(start, end, expectedDistanceMeters: 220);
      expect(r2.fromPedRoute, isTrue);
      expect(r2.fromCache, isTrue);
      expect(calls, 1);

      // New service instance loads disk cache cleanly.
      final svc2 = PedRouteService(httpClient: client, cacheFile: cacheFile);
      final r3 = await svc2.fetchRoute(start, end, expectedDistanceMeters: 220);
      expect(r3.fromPedRoute, isTrue);
      expect(r3.fromCache, isTrue);
      expect(calls, 1);

      // Negative cache test on HTTP 500.
      var failCalls = 0;
      final failClient = MockClient((_) async {
        failCalls++;
        return http.Response('server error', 500);
      });
      final failSvc = PedRouteService(httpClient: failClient);
      final f1 = await failSvc.fetchRoute(start, end, expectedDistanceMeters: 220);
      expect(f1.fromPedRoute, isFalse);
      expect(f1.path.isActualFootpath, isFalse);
      expect(failCalls, 1);

      final f2 = await failSvc.fetchRoute(start, end, expectedDistanceMeters: 220);
      expect(f2.fromPedRoute, isFalse);
      expect(f2.fromCache, isTrue);
      expect(f2.rejectedReason, 'negative_cache');
      expect(failCalls, 1);
    });

    test('request rejects anomalous polyline returned by server', () async {
      final client = MockClient((_) async {
        // ~2.8 km detour when expected walk is 200m -> rejected by anomaly guard.
        return http.Response(
          _pedRouteJson([
            [114.1581, 22.2819],
            [114.1700, 22.2900],
            [114.1595, 22.2830],
          ]),
          200,
        );
      });
      final svc = PedRouteService(httpClient: client);
      final res = await svc.fetchRoute(start, end, expectedDistanceMeters: 200);
      expect(res.fromPedRoute, isFalse);
      expect(res.path.isActualFootpath, isFalse);
      expect(res.rejectedReason, startsWith('anomaly:'));
    });

    testWidgets('WalkLegMapScreen shows PedRoute attribution on success and schematic on failure',
        (tester) async {
      final okClient = MockClient((_) async => http.Response(
            _pedRouteJson([
              [114.1581, 22.2819],
              [114.1588, 22.2825],
              [114.1595, 22.2830],
            ]),
            200,
          ));
      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: WalkLegMapScreen(
          fromLabel: '中環站',
          toLabel: '香港站',
          start: start,
          end: end,
          durationMinutes: 3,
          distanceMeters: 220,
          pedRouteService: PedRouteService(httpClient: okClient),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text(kWalkLegActualFootpathLabel), findsOneWidget);
      expect(find.text(kPedRouteAttributionZh), findsOneWidget);

      final failClient = MockClient((_) async => http.Response('err', 503));
      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: WalkLegMapScreen(
          fromLabel: '中環站',
          toLabel: '香港站',
          start: start,
          end: end,
          durationMinutes: 3,
          distanceMeters: 220,
          pedRouteService: PedRouteService(httpClient: failClient),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text(kWalkLegSchematicLabel), findsOneWidget);
    });
  });
}
