import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/config/app_config.dart';
import 'package:hophk_transit/map/offline_ped_graph_manager.dart';
import 'package:hophk_transit/map/pedestrian_pathfinder.dart';
import 'package:hophk_transit/ui/widgets/walk_leg_map_sheet.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

/// Builds raw `HPED` v1 bytes for deterministic unit tests.
Uint8List buildSyntheticHpedRaw({
  required List<LatLng> nodes,
  required List<(int, int, int, int)> edges,
}) {
  final total = 16 + nodes.length * 8 + edges.length * 11;
  final buf = ByteData(total);
  // Magic "HPED"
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
  // L-shaped footpath: A -> corner B -> C (no straight diagonal shortcut).
  const nodeA = LatLng(22.2810, 114.1580);
  const nodeB = LatLng(22.2810, 114.1590);
  const nodeC = LatLng(22.2820, 114.1590);

  test('HPED v1 parser + A* follows L-shaped footpath instead of straight line', () {
    final raw = buildSyntheticHpedRaw(
      nodes: const [nodeA, nodeB, nodeC],
      edges: const [
        (0, 1, 103, 0),
        (1, 2, 111, 0),
      ],
    );
    final gz = gzip.encode(raw);
    expect(PedestrianPathfinder.validateGzippedBytes(gz), isTrue);

    final pf = PedestrianPathfinder.fromGzippedBytes(gz);
    expect(pf.nodeCount, 3);
    expect(pf.edgeCount, 2);

    final res = pf.findPath(nodeA, nodeC);
    expect(res.isActualFootpath, isTrue);
    expect(res.points.length, 3);
    // Must pass through corner nodeB
    expect(res.points[1].latitude, closeTo(nodeB.latitude, 1e-5));
    expect(res.points[1].longitude, closeTo(nodeB.longitude, 1e-5));
    expect(res.distanceMeters, closeTo(214.0, 1.0));

    // Distant point (> 150m from graph) falls back cleanly
    final far = pf.findPath(nodeA, const LatLng(22.3500, 114.2500));
    expect(far.isActualFootpath, isFalse);
    expect(far.points, [nodeA, const LatLng(22.3500, 114.2500)]);
  });

  test('OfflinePedGraphManager handles HTTP 404 ped-v1 fallback and preserves LKG when offline', () async {
    final tmpDir = Directory.systemTemp.createTempSync('hophk_ped_mgr_');
    addTearDown(() => tmpDir.deleteSync(recursive: true));

    final raw = buildSyntheticHpedRaw(
      nodes: const [nodeA, nodeB, nodeC],
      edges: const [(0, 1, 103, 0), (1, 2, 111, 0)],
    );
    final gz = Uint8List.fromList(gzip.encode(raw));
    final sha = sha256.convert(gz).toString();
    final manifestJson = jsonEncode({
      'schema_version': 1,
      'pack_id': 'hk_pedestrian_graph',
      'version': 'ped-v1',
      'url':
          'https://github.com/dominicwong437-ops/hophk-transit/releases/download/ped-v1/hk_pedestrian_graph.bin.gz',
      'bytes': gz.length,
      'sha256': sha,
      'node_count': 3,
      'edge_count': 2,
      'attribution': AppConfig.offlinePedGraphAttributionLabel,
      'licence': 'CSDI Terms of Use',
    });

    final seenUrls = <String>[];
    final client = MockClient((req) async {
      seenUrls.add(req.url.toString());
      if (req.url.toString() == AppConfig.offlinePedGraphManifestUrl) {
        return http.Response('Not Found', 404);
      }
      if (req.url.toString() == AppConfig.offlinePedGraphFallbackManifestUrl) {
        return http.Response(
          manifestJson,
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      if (req.url.toString().endsWith('hk_pedestrian_graph.bin.gz')) {
        return http.Response.bytes(gz, 200);
      }
      return http.Response('Not Found', 404);
    });

    final mgr = OfflinePedGraphManager(
      storageDirProvider: () async => tmpDir,
      client: client,
    );
    await mgr.initialize();
    expect(mgr.state.status, OfflinePedGraphStatus.absent);

    final manifest = await mgr.fetchManifest();
    expect(seenUrls, [
      AppConfig.offlinePedGraphManifestUrl,
      AppConfig.offlinePedGraphFallbackManifestUrl,
    ]);
    final ok = await mgr.downloadPack(manifest);
    expect(ok, isTrue);
    expect(mgr.state.isReady, isTrue);

    final pf = await mgr.loadPathfinder();
    expect(pf, isNotNull);
    expect(pf!.findPath(nodeA, nodeC).isActualFootpath, isTrue);

    // Offline update check preserves ready LKG pack silently
    final offlineMgr = OfflinePedGraphManager(
      storageDirProvider: () async => tmpDir,
      client: MockClient((_) async => throw const SocketException('offline')),
    );
    await offlineMgr.initialize();
    expect(offlineMgr.state.isReady, isTrue);
    final updated = await offlineMgr.checkAndUpdateIfNeeded();
    expect(updated, isFalse);
    expect(offlineMgr.state.isReady, isTrue);
  });

  testWidgets('WalkLegMapScreen shows actual footpath when resolved vs schematic fallback', (tester) async {
    final raw = buildSyntheticHpedRaw(
      nodes: const [nodeA, nodeB, nodeC],
      edges: const [(0, 1, 103, 0), (1, 2, 111, 0)],
    );
    final pf = PedestrianPathfinder.fromRawBytes(raw);

    // With actual footpath
    await tester.pumpWidget(
      MaterialApp(
        home: WalkLegMapScreen(
          fromLabel: '中環站',
          toLabel: '中環碼頭',
          start: nodeA,
          end: nodeC,
          durationMinutes: 3,
          distanceMeters: 150,
          pathfinder: pf,
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('walk_leg_map_title')), findsOneWidget);
    expect(find.text('步行路線'), findsOneWidget);
    expect(find.byKey(const Key('walk_map_compass_btn')), findsOneWidget);
    expect(find.byKey(const Key('walk_map_zoom_in_btn')), findsOneWidget);
    expect(find.byKey(const Key('walk_map_zoom_out_btn')), findsOneWidget);
    expect(find.byKey(const Key('walk_map_info_card')), findsOneWidget);
    expect(find.text(kWalkLegActualFootpathLabel), findsOneWidget);
    expect(find.text(kWalkLegSchematicLabel), findsNothing);
    expect(find.byType(TileLayer), findsNothing);

    final actualPoly = tester
        .widget<PolylineLayer>(find.byKey(const Key('walk_leg_polyline_layer')))
        .polylines
        .first;
    expect(actualPoly.points.length, 3);

    // Without footpath (schematic fallback)
    await tester.pumpWidget(
      const MaterialApp(
        home: WalkLegMapScreen(
          fromLabel: '中環站',
          toLabel: '中環碼頭',
          start: nodeA,
          end: nodeC,
          durationMinutes: 3,
          distanceMeters: 150,
        ),
      ),
    );
    await tester.pump();

    expect(find.text(kWalkLegSchematicLabel), findsOneWidget);
    expect(find.text(kWalkLegActualFootpathLabel), findsNothing);
    expect(find.byType(TileLayer), findsNothing);

    final fallbackPoly = tester
        .widget<PolylineLayer>(find.byKey(const Key('walk_leg_polyline_layer')))
        .polylines
        .first;
    expect(fallbackPoly.points.length, 2);
  });
}
