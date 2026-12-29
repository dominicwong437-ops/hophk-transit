import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/config/app_config.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/map/offline_map_manager.dart';
import 'package:hophk_transit/map/offline_pmtiles_theme.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/ui/nearby_map_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/widgets/route_shape_map_card.dart';
import 'package:hophk_transit/ui/widgets/walk_leg_map_sheet.dart';
import 'package:latlong2/latlong.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Uint8List _fakePmTilesV3({int extraBytes = 64}) {
  final bytes = Uint8List(127 + extraBytes);
  final magic = utf8.encode('PMTiles');
  bytes.setRange(0, magic.length, magic);
  bytes[7] = 3; // spec version 3
  return bytes;
}

OfflineMapManifest _manifestFor(
  Uint8List payload, {
  String? shaOverride,
  int? bytesOverride,
  String? urlOverride,
}) {
  return OfflineMapManifest(
    schemaVersion: 1,
    packId: 'hk-protomaps-v1',
    version: '20261226',
    url: urlOverride ??
        'https://github.com/dominicwong437-ops/hophk-transit/releases/download/map-v1/hk_z10_z15.pmtiles',
    bytes: bytesOverride ?? payload.length,
    sha256: shaOverride ?? sha256.convert(payload).toString(),
    bbox: const [113.82, 22.14, 114.45, 22.58],
    minZoom: 10,
    maxZoom: 15,
    schema: 'protomaps-v4',
    attribution: AppConfig.offlineMapAttributionLabel,
    licence: 'ODbL 1.0',
  );
}

Future<DatabaseManager> _createMinimalDb(Directory dir) async {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  final seedBytes = await File('assets/seed/hophk_seed.db').readAsBytes();
  final dm = DatabaseManager(
    dbFactory: databaseFactoryFfi,
    rootDirectory: dir,
    seedBytesLoader: () async => seedBytes,
  );
  await dm.initialize();
  return dm;
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('hophk_t27c_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('default state is absent with zero network calls', () async {
    var requests = 0;
    final client = MockClient((_) async {
      requests++;
      return http.Response('unexpected', 500);
    });
    final mgr = OfflineMapManager(
      mapsDirProvider: () async => Directory(p.join(tempDir.path, 'maps')),
      client: client,
    );
    await mgr.initialize();
    expect(mgr.state.status, OfflineMapStatus.absent);
    expect(mgr.state.isReady, isFalse);
    expect(requests, 0);
    mgr.dispose();
  });

  test('opt-in download verifies bytes + sha256 and atomically swaps', () async {
    final payload = _fakePmTilesV3(extraBytes: 256);
    final manifest = _manifestFor(payload);
    final mapsDir = Directory(p.join(tempDir.path, 'maps'));

    final client = MockClient.streaming((req, _) async {
      return http.StreamedResponse(Stream.value(payload), 200);
    });
    final mgr = OfflineMapManager(
      mapsDirProvider: () async => mapsDir,
      client: client,
    );
    await mgr.initialize();
    final ok = await mgr.downloadPack(manifest);
    expect(ok, isTrue);
    expect(mgr.state.status, OfflineMapStatus.ready);
    expect(mgr.state.attributionLabel, AppConfig.offlineMapAttributionLabel);
    expect(await File(p.join(mapsDir.path, OfflineMapManager.packFileName)).exists(), isTrue);
    expect(await File(p.join(mapsDir.path, OfflineMapManager.tmpFileName)).exists(), isFalse);
    mgr.dispose();
  });

  test('sha256 mismatch rejects download, cleans .tmp, preserves prior pack', () async {
    final goodPayload = _fakePmTilesV3(extraBytes: 128);
    final goodManifest = _manifestFor(goodPayload);
    final mapsDir = Directory(p.join(tempDir.path, 'maps'));

    var serveBad = false;
    final badPayload = _fakePmTilesV3(extraBytes: 128)..[100] = 0xFF;
    final client = MockClient.streaming((req, _) async {
      return http.StreamedResponse(Stream.value(serveBad ? badPayload : goodPayload), 200);
    });
    final mgr = OfflineMapManager(
      mapsDirProvider: () async => mapsDir,
      client: client,
    );

    // Seed valid pack first.
    expect(await mgr.downloadPack(goodManifest), isTrue);
    expect(mgr.state.status, OfflineMapStatus.ready);

    // Now serve corrupted bytes claiming the good SHA-256.
    serveBad = true;
    final ok = await mgr.downloadPack(goodManifest);
    expect(ok, isFalse);
    expect(mgr.state.status, OfflineMapStatus.ready); // prior pack preserved
    expect(mgr.state.errorMessage, contains('SHA-256'));
    expect(await File(p.join(mapsDir.path, OfflineMapManager.tmpFileName)).exists(), isFalse);
    final storedBytes = await File(p.join(mapsDir.path, OfflineMapManager.packFileName)).readAsBytes();
    expect(storedBytes, equals(goodPayload));
    mgr.dispose();
  });

  test('byte count mismatch rejects download and cleans .tmp', () async {
    final payload = _fakePmTilesV3(extraBytes: 64);
    final manifest = _manifestFor(payload, bytesOverride: payload.length + 50);
    final mapsDir = Directory(p.join(tempDir.path, 'maps'));

    final client = MockClient.streaming((req, _) async {
      return http.StreamedResponse(Stream.value(payload), 200);
    });
    final mgr = OfflineMapManager(
      mapsDirProvider: () async => mapsDir,
      client: client,
    );
    final ok = await mgr.downloadPack(manifest);
    expect(ok, isFalse);
    expect(mgr.state.status, OfflineMapStatus.error);
    expect(mgr.state.errorMessage, contains('Size mismatch'));
    expect(await File(p.join(mapsDir.path, OfflineMapManager.tmpFileName)).exists(), isFalse);
    mgr.dispose();
  });

  test('corrupt file on disk sets corrupt status and deletePack returns absent', () async {
    final mapsDir = Directory(p.join(tempDir.path, 'maps'));
    await mapsDir.create(recursive: true);
    final pack = File(p.join(mapsDir.path, OfflineMapManager.packFileName));
    await pack.writeAsBytes(utf8.encode('NOT_A_VALID_PMTILES_ARCHIVE' * 10));

    final mgr = OfflineMapManager(mapsDirProvider: () async => mapsDir);
    await mgr.initialize();
    expect(mgr.state.status, OfflineMapStatus.corrupt);
    expect(mgr.state.isReady, isFalse);

    await mgr.deletePack();
    expect(mgr.state.status, OfflineMapStatus.absent);
    expect(await pack.exists(), isFalse);
    mgr.dispose();
  });

  testWidgets('NearbyMapScreen shows Option E fallback badge, offline sheet, and Wi-Fi advisory', (tester) async {
    late Directory dbDir;
    late Directory mapsDir;
    late DatabaseManager dm;
    late OfflineMapManager mgr;

    await tester.runAsync(() async {
      dbDir = Directory(p.join(tempDir.path, 'db'));
      await dbDir.create(recursive: true);
      mapsDir = Directory(p.join(tempDir.path, 'maps'));
      await mapsDir.create(recursive: true);
      // Write corrupt pack to verify corrupt fallback badge + remove button.
      await File(p.join(mapsDir.path, OfflineMapManager.packFileName))
          .writeAsBytes(utf8.encode('CORRUPT' * 30));

      dm = await _createMinimalDb(dbDir);
      mgr = OfflineMapManager(mapsDirProvider: () async => mapsDir);
      await mgr.initialize();
    });

    final repo = TransitRepository(dm);
    final eta = EtaCoordinator();

    await tester.pumpWidget(
      MaterialApp(
        home: NearbyMapScreen(
          repository: repo,
          etaCoordinator: eta,
          onSetPlannerOrigin: (_) {},
          onSetPlannerDestination: (_) {},
          enableTiles: false,
          offlineMapManager: mgr,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pump();

    expect(find.byKey(const Key('nearby_offline_map_badge')), findsOneWidget);
    expect(find.text(AppConfig.offlineMapFallbackBadge), findsOneWidget);

    await tester.tap(find.byKey(const Key('nearby_offline_map_button')));
    await tester.pumpAndSettle();

    expect(find.textContaining('Wi-Fi'), findsOneWidget);
    expect(find.byKey(const Key('nearby_offline_map_download')), findsOneWidget);
    expect(find.byKey(const Key('nearby_offline_map_delete')), findsOneWidget);
    expect(find.text(AppConfig.offlineMapAttributionLabel), findsOneWidget);

    final deleteBtn = tester.widget<OutlinedButton>(
      find.byKey(const Key('nearby_offline_map_delete')),
    );
    await tester.runAsync(() async {
      deleteBtn.onPressed!();
      for (var i = 0; i < 20 && mgr.state.status != OfflineMapStatus.absent; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    });
    await tester.pumpAndSettle();
    expect(mgr.state.status, OfflineMapStatus.absent);
    expect(find.textContaining('Default transit grid (0 MB'), findsOneWidget);

    mgr.dispose();
    await tester.runAsync(() => dm.close());
  });

  test('T27c-fix1: rejects HTTP and arbitrary hosts and >40MB manifest bytes', () async {
    final payload = _fakePmTilesV3(extraBytes: 32);
    final good = _manifestFor(payload).toJson();

    // Cleartext HTTP rejected
    expect(
      () => OfflineMapManifest.fromJson({
        ...good,
        'url': 'http://github.com/dominicwong437-ops/hophk-transit/releases/download/map-v1/hk.pmtiles',
      }),
      throwsFormatException,
    );
    // Arbitrary HTTPS host rejected
    expect(
      () => OfflineMapManifest.fromJson({
        ...good,
        'url': 'https://evil.example.com/hk.pmtiles',
      }),
      throwsFormatException,
    );
    // >40 MB cap rejected (even though previously 80 MB was allowed)
    expect(
      () => OfflineMapManifest.fromJson({
        ...good,
        'bytes': AppConfig.offlineMapDefaultMaxBytes + 1,
      }),
      throwsFormatException,
    );

    // GitHub Pages URL for this repo IS allowed
    final pagesManifest = OfflineMapManifest.fromJson({
      ...good,
      'url': 'https://dominicwong437-ops.github.io/hophk-transit/v1/hk.pmtiles',
    });
    expect(pagesManifest.url, contains('dominicwong437-ops.github.io'));

    // Defense-in-depth in downloadPack() for direct constructor bypass
    final badManifest = _manifestFor(payload, urlOverride: 'https://evil.example.com/hk.pmtiles');
    var requests = 0;
    final client = MockClient((_) async {
      requests++;
      return http.Response('nope', 200);
    });
    final mgr = OfflineMapManager(
      mapsDirProvider: () async => Directory(p.join(tempDir.path, 'maps')),
      client: client,
    );
    expect(await mgr.downloadPack(badManifest), isFalse);
    expect(requests, 0);
    mgr.dispose();
  });

  test('T27c-fix1: aborts oversize stream immediately and cleans .tmp', () async {
    final payload = _fakePmTilesV3(extraBytes: 64);
    final manifest = _manifestFor(payload);
    final mapsDir = Directory(p.join(tempDir.path, 'maps'));
    final client = MockClient.streaming((req, _) async {
      final controller = StreamController<List<int>>();
      controller.add(payload); // == manifest.bytes
      controller.add(Uint8List(16)); // exceeds manifest.bytes!
      controller.close();
      return http.StreamedResponse(controller.stream, 200);
    });
    final mgr = OfflineMapManager(
      mapsDirProvider: () async => mapsDir,
      client: client,
    );
    final ok = await mgr.downloadPack(manifest);
    expect(ok, isFalse);
    expect(mgr.state.status, OfflineMapStatus.error);
    expect(mgr.state.errorMessage, contains('exceeded allowed size'));
    expect(await File(p.join(mapsDir.path, OfflineMapManager.tmpFileName)).exists(), isFalse);
    mgr.dispose();
  });

  test('T27c-fix1: initialize() rejects truncated file with valid PMTiles header', () async {
    final fullPayload = _fakePmTilesV3(extraBytes: 256);
    final manifest = _manifestFor(fullPayload);
    final mapsDir = Directory(p.join(tempDir.path, 'maps'));
    await mapsDir.create(recursive: true);

    // Truncated file that still starts with valid PMTiles\x03 magic and >= 127 bytes.
    final truncated = fullPayload.sublist(0, fullPayload.length - 40);
    await File(p.join(mapsDir.path, OfflineMapManager.packFileName)).writeAsBytes(truncated);
    await File(p.join(mapsDir.path, OfflineMapManager.manifestFileName))
        .writeAsString(jsonEncode(manifest.toJson()));

    final mgr = OfflineMapManager(mapsDirProvider: () async => mapsDir);
    await mgr.initialize();
    expect(mgr.state.status, OfflineMapStatus.corrupt);
    expect(mgr.state.errorMessage, contains('truncated'));

    // Also reject same-length file with flipped byte (SHA-256 mismatch on init).
    final flipped = Uint8List.fromList(fullPayload)..[140] ^= 0xAA;
    await File(p.join(mapsDir.path, OfflineMapManager.packFileName)).writeAsBytes(flipped);
    await mgr.initialize();
    expect(mgr.state.status, OfflineMapStatus.corrupt);
    expect(mgr.state.errorMessage, contains('SHA-256'));
    mgr.dispose();
  });

  test('T27c-fix1: stream timeout aborts cleanly and removes .tmp', () async {
    final payload = _fakePmTilesV3(extraBytes: 64);
    final manifest = _manifestFor(payload);
    final mapsDir = Directory(p.join(tempDir.path, 'maps'));
    final client = MockClient.streaming((req, _) async {
      final controller = StreamController<List<int>>();
      controller.add(payload.sublist(0, 32));
      // Intentionally never closes -> triggers streamTimeout.
      return http.StreamedResponse(controller.stream, 200);
    });
    final mgr = OfflineMapManager(
      mapsDirProvider: () async => mapsDir,
      client: client,
      streamTimeout: const Duration(milliseconds: 60),
    );
    final ok = await mgr.downloadPack(manifest);
    expect(ok, isFalse);
    expect(mgr.state.status, OfflineMapStatus.error);
    expect(await File(p.join(mapsDir.path, OfflineMapManager.tmpFileName)).exists(), isFalse);
    mgr.dispose();
  });

  test('Item 8: offlineMapManifestUrl points to map-latest pointer with map-v1 fallback and passes allowlist', () {
    expect(
      AppConfig.offlineMapManifestUrl,
      'https://github.com/dominicwong437-ops/hophk-transit/releases/download/map-latest/offline_map_manifest.json',
    );
    expect(
      AppConfig.offlineMapFallbackManifestUrl,
      'https://github.com/dominicwong437-ops/hophk-transit/releases/download/map-v1/offline_map_manifest.json',
    );
    final uri = validateOfflineMapUrl(AppConfig.offlineMapManifestUrl);
    expect(uri.scheme, 'https');
    expect(uri.host, 'github.com');
    final fbUri = validateOfflineMapUrl(AppConfig.offlineMapFallbackManifestUrl);
    expect(fbUri.scheme, 'https');
    expect(fbUri.host, 'github.com');
  });

  test('Item 8: end-to-end fetchManifest -> downloadPack -> initialize reload and hash mismatch fallback', () async {
    final payload = _fakePmTilesV3(extraBytes: 512);
    final goodManifestJson = {
      ..._manifestFor(payload).toJson(),
      'zoom_range': 'z10-z15',
    };
    final mapsDir = Directory(p.join(tempDir.path, 'maps'));
    var serveCorrupt = false;
    final corruptPayload = Uint8List.fromList(payload)..[payload.length - 1] ^= 0xFF;

    final client = MockClient.streaming((req, _) async {
      if (req.url.toString() == AppConfig.offlineMapManifestUrl) {
        return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(goodManifestJson))),
          200,
        );
      }
      if (req.url.toString() == goodManifestJson['url']) {
        return http.StreamedResponse(
          Stream.value(serveCorrupt ? corruptPayload : payload),
          200,
        );
      }
      return http.StreamedResponse(Stream.value(utf8.encode('not found')), 404);
    });

    final mgr = OfflineMapManager(
      mapsDirProvider: () async => mapsDir,
      client: client,
    );

    // 1. Fetch manifest from hosted release URL & download valid pack.
    final fetched = await mgr.fetchManifest();
    expect(fetched.url, goodManifestJson['url']);
    expect(await mgr.downloadPack(fetched), isTrue);
    expect(mgr.state.status, OfflineMapStatus.ready);
    expect(mgr.state.isReady, isTrue);
    expect(mgr.state.attributionLabel, AppConfig.offlineMapAttributionLabel);

    // 2. Reload from disk (offline) verifies bytes + SHA-256 + header and stays ready.
    final reloaded = OfflineMapManager(mapsDirProvider: () async => mapsDir);
    await reloaded.initialize();
    expect(reloaded.state.status, OfflineMapStatus.ready);
    expect(reloaded.state.isReady, isTrue);
    reloaded.dispose();

    // 3. Hash mismatch on a fresh manager fails closed to error (grid fallback) and cleans .tmp.
    serveCorrupt = true;
    final cleanDir = Directory(p.join(tempDir.path, 'maps_bad'));
    final badMgr = OfflineMapManager(
      mapsDirProvider: () async => cleanDir,
      client: client,
    );
    final badManifest = await badMgr.fetchManifest();
    expect(await badMgr.downloadPack(badManifest), isFalse);
    expect(badMgr.state.status, OfflineMapStatus.error);
    expect(badMgr.state.isReady, isFalse);
    expect(badMgr.state.attributionLabel, AppConfig.mapTileAttributionLabel);
    expect(await File(p.join(cleanDir.path, OfflineMapManager.tmpFileName)).exists(), isFalse);
    expect(await File(p.join(cleanDir.path, OfflineMapManager.packFileName)).exists(), isFalse);

    badMgr.dispose();
    mgr.dispose();
  });

  test('UI-S4g: buildDeclutteredProtomapsTheme removes pois/shop layers while keeping roads/water/places', () {
    final theme = buildDeclutteredProtomapsTheme();
    final ids = theme.layers.map((l) => l.id.toLowerCase()).toList();
    expect(ids.any(isExcludedPoiLayerId), isFalse);
    expect(ids.contains('pois'), isFalse);
    expect(ids.contains('water'), isTrue);
    expect(ids.contains('roads_major'), isTrue);
    expect(ids.contains('places_locality'), isTrue);
    expect(isExcludedPoiLayerId('pois'), isTrue);
    expect(isExcludedPoiLayerId('poi_labels'), isTrue);
    expect(isExcludedPoiLayerId('shop_icons'), isTrue);
    expect(isExcludedPoiLayerId('roads_major'), isFalse);
  });

  test('UI-S4g: checkAndUpdateIfNeeded updates on new sha256 and preserves LKG silently when offline', () async {
    final mapsDir = Directory(p.join(tempDir.path, 'maps_auto'));
    final v1 = _fakePmTilesV3(extraBytes: 64);
    final v2 = _fakePmTilesV3(extraBytes: 96);
    final m1 = _manifestFor(v1);
    final m2 = _manifestFor(v2);

    var failFetch = false;
    var activeManifest = m1;
    var activePayload = v1;

    final client = MockClient.streaming((req, _) async {
      if (failFetch) {
        throw const SocketException('offline');
      }
      if (req.url.toString().endsWith('offline_map_manifest.json')) {
        return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(activeManifest.toJson()))),
          200,
        );
      }
      return http.StreamedResponse(Stream.value(activePayload), 200);
    });

    final mgr = OfflineMapManager(
      mapsDirProvider: () async => mapsDir,
      client: client,
    );

    expect(await mgr.downloadPack(m1), isTrue);
    expect(mgr.state.manifest?.sha256, m1.sha256);

    // Same sha256 -> no update.
    expect(await mgr.checkAndUpdateIfNeeded(), isFalse);
    expect(mgr.state.status, OfflineMapStatus.ready);

    // Offline error -> returns false silently, LKG pack preserved.
    failFetch = true;
    expect(await mgr.checkAndUpdateIfNeeded(), isFalse);
    expect(mgr.state.status, OfflineMapStatus.ready);
    expect(mgr.state.manifest?.sha256, m1.sha256);

    // New sha256 -> updates atomically.
    failFetch = false;
    activeManifest = m2;
    activePayload = v2;
    expect(await mgr.checkAndUpdateIfNeeded(), isTrue);
    expect(mgr.state.status, OfflineMapStatus.ready);
    expect(mgr.state.manifest?.sha256, m2.sha256);
    mgr.dispose();
  });

  test('BATCH MAP-IMPL: all 4 map surfaces use HopHkOfflineVectorLayer with zero online TileLayer/HTTP', () {
    for (final rel in [
      'lib/ui/home_map_first_screen.dart',
      'lib/ui/nearby_map_screen.dart',
      'lib/ui/widgets/route_shape_map_card.dart',
      'lib/ui/widgets/walk_leg_map_sheet.dart',
    ]) {
      final src = File(rel).readAsStringSync();
      expect(
        RegExp(r'\bTileLayer\s*\(').hasMatch(src),
        isFalse,
        reason: 'Unexpected online TileLayer found in $rel',
      );
      expect(
        RegExp(r'package:vector_map_tiles').hasMatch(src),
        isFalse,
        reason: 'Legacy vector_map_tiles import found in $rel',
      );
      expect(
        RegExp(r'https?://.*(tile|landsd|protomaps|glyph)').hasMatch(src),
        isFalse,
        reason: 'Unexpected HTTP tile/glyph URL found in $rel',
      );
      expect(src, contains('HopHkOfflineVectorLayer'));
      expect(src, contains('kOfflineMapMinZoom'));
      expect(src, contains('kOfflineMapMaxZoom'));
      expect(src, contains('clampOfflineMapZoom'));
    }

    final adapterSrc = File('lib/map/offline_vector_map_adapter.dart').readAsStringSync();
    expect(adapterSrc, contains('glyphs: null'));
    expect(adapterSrc, contains('labelMode: LabelMode.screen'));
    expect(adapterSrc, contains('diskCacheMaximumSizeInBytes: 0'));
    expect(adapterSrc, contains('cacheBytesToDisk => false'));
    expect(adapterSrc, contains('brightness: Brightness.light'));
  });

  test('BATCH MAP-IMPL: shouldDeclutterWalkMarkers separates close endpoints and keeps distant ones centered', () {
    const start = LatLng(22.2819, 114.1581);
    const closeEnd = LatLng(22.2821, 114.1582); // ~24 m
    const farEnd = LatLng(22.2840, 114.1600); // ~300 m

    expect(shouldDeclutterWalkMarkers(start, closeEnd), isTrue);
    expect(shouldDeclutterWalkMarkers(start, farEnd), isFalse);
  });

  test('UI-S4g-fix1: fetchManifest retries once against map-v1 fallback on HTTP 404 from map-latest', () async {
    final payload = _fakePmTilesV3(extraBytes: 64);
    final manifest = _manifestFor(payload);
    final requested = <String>[];

    final client = MockClient((req) async {
      requested.add(req.url.toString());
      if (req.url.toString() == AppConfig.offlineMapManifestUrl) {
        return http.Response('Not Found', 404);
      }
      if (req.url.toString() == AppConfig.offlineMapFallbackManifestUrl) {
        return http.Response.bytes(
          utf8.encode(jsonEncode(manifest.toJson())),
          200,
          headers: const {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('Unexpected', 500);
    });

    final mgr = OfflineMapManager(
      mapsDirProvider: () async => Directory(p.join(tempDir.path, 'maps_fb')),
      client: client,
    );
    final fetched = await mgr.fetchManifest();
    expect(fetched.sha256, manifest.sha256);
    expect(requested, [
      AppConfig.offlineMapManifestUrl,
      AppConfig.offlineMapFallbackManifestUrl,
    ]);
    expect(AppConfig.offlineMapManifestUrl, contains('/map-latest/'));
    expect(AppConfig.offlineMapFallbackManifestUrl, contains('/map-v1/'));
    mgr.dispose();
  });

  testWidgets('UI-S4g-fix1: RouteDetailScreen forwards offlineMapManager to RouteShapeMapCard', (tester) async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final mgr = OfflineMapManager(
      mapsDirProvider: () async => Directory(p.join(tempDir.path, 'maps_rd')),
    );
    final route = const TransitRoute(
      routeUid: 'KMB:1A:O:1',
      operatorCode: 'KMB',
      mode: 'bus',
      routeCode: '1A',
      bound: 'O',
      svcType: '1',
      isJointOp: false,
      origZh: '中秀茂坪',
      origEn: 'Sau Mau Ping',
      destZh: '尖沙咀碼頭',
      destEn: 'Star Ferry',
      active: true,
      sourceId: 'test',
    );
    final detail = RouteDetail(
      route: route,
      stops: const [],
      siblingDirections: [route],
      minFareCents: 680,
      maxFareCents: 680,
    );
    final shape = const RouteShape(
      routeUid: 'KMB:1A:O:1',
      polyline: '',
      points: [LatLng(22.318, 114.231), LatLng(22.294, 114.169)],
      sourceType: 'csdi',
      pointCount: 2,
    );
    final dbMgr = DatabaseManager();
    final repo = TransitRepository(dbMgr);
    final eta = EtaCoordinator();

    await tester.pumpWidget(
      MaterialApp(
        home: RouteDetailScreen(
          initialRouteUid: route.routeUid,
          repository: repo,
          etaCoordinator: eta,
          initialDetail: detail,
          initialRouteShape: shape,
          offlineMapManager: mgr,
        ),
      ),
    );
    await tester.pump();

    final card = tester.widget<RouteShapeMapCard>(find.byType(RouteShapeMapCard));
    expect(identical(card.offlineMapManager, mgr), isTrue);

    eta.dispose();
    mgr.dispose();
  });
}
