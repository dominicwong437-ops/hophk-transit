import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/places/place_models.dart';
import 'package:hophk_transit/places/place_search_service.dart';
import 'package:hophk_transit/places/smart_search_utils.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/bbi_query_sheet.dart';
import 'package:hophk_transit/ui/widgets/route_timetable_view.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  group('UI-WIRE-1 Item 1: Ferry variants & timetable display', () {
    testWidgets('RouteTimetableView renders ferry class/deck variants and fares', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: RouteTimetableView(
                frequencies: const [],
                firstLast: const [
                  FirstLastInfo(dayType: 'WEEKDAY', firstTime: '06:30', lastTime: '23:30'),
                ],
                ferryVariants: const [
                  FerryVariantInfo(
                    variantCode: 'ORD',
                    fareClass: 'LOWER',
                    dayType: 'WEEKDAY',
                    fareFullCents: 400,
                    headwayMinSec: 600,
                    firstTime: '06:30',
                    lastTime: '23:30',
                  ),
                  FerryVariantInfo(
                    variantCode: 'FAST',
                    fareClass: '',
                    dayType: 'WEEKDAY',
                    fareFullCents: 2890,
                    headwayMinSec: 1800,
                    firstTime: '07:00',
                    lastTime: '23:00',
                  ),
                ],
                referenceTime: DateTime(2026, 12, 30, 10, 0),
                selectedDayType: 'WEEKDAY',
              ),
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('route_timetable_ferry_variants')), findsOneWidget);
      expect(find.text('船種及票價'), findsOneWidget);
      expect(find.text('普通船・下層'), findsOneWidget);
      expect(find.text('快船'), findsOneWidget);
      expect(find.text('\$4.0'), findsOneWidget);
      expect(find.text('\$28.9'), findsOneWidget);
    });
  });

  group('UI-WIRE-1 Item 2: Exclude directions terminating at current stop', () {
    test('drops 41M往荃灣站, TML往屯門, 506-1往屯門站 at terminus while keeping circular and opposite bounds', () async {
      final dir = await Directory.systemTemp.createTemp('ui_wire_1_');
      final dbPath = '${dir.path}/test.db';
      try {
        final rawDb = await databaseFactoryFfi.openDatabase(dbPath);
        await rawDb.execute('''
          CREATE TABLE route (
            route_uid TEXT PRIMARY KEY, operator TEXT, mode TEXT, route_code TEXT,
            bound TEXT, svc_type TEXT, is_joint_op INTEGER, orig_zh TEXT, orig_en TEXT,
            dest_zh TEXT, dest_en TEXT, gtfs_id TEXT, active INTEGER, source_id TEXT
          );
        ''');
        await rawDb.execute('''
          CREATE TABLE route_stop (
            route_uid TEXT, stop_uid TEXT, seq INTEGER
          );
        ''');
        await rawDb.execute('CREATE TABLE stop (stop_uid TEXT PRIMARY KEY);');
        await rawDb.insert('stop', {'stop_uid': 'TW:BUS'});
        await rawDb.execute('CREATE TABLE stop_fts (name TEXT);');
        await rawDb.execute('CREATE TABLE stop_alias (stop_uid TEXT);');
        await rawDb.execute('PRAGMA user_version = 4;');

        // 41M terminating at 荃灣站巴士總站 (seq 2 == last)
        await rawDb.insert('route', {
          'route_uid': 'KMB:41M:I:1', 'operator': 'KMB', 'mode': 'BUS',
          'route_code': '41M', 'bound': 'I', 'svc_type': '1', 'is_joint_op': 0,
          'orig_zh': '青衣邨', 'orig_en': 'Ching Yi', 'dest_zh': '荃灣站',
          'dest_en': 'Tsuen Wan Station', 'active': 1, 'source_id': 'test',
        });
        await rawDb.insert('route_stop', {'route_uid': 'KMB:41M:I:1', 'stop_uid': 'KMB:START', 'seq': 1});
        await rawDb.insert('route_stop', {'route_uid': 'KMB:41M:I:1', 'stop_uid': 'TW:BUS', 'seq': 2});

        // 41M opposite direction starting at 荃灣站巴士總站 (seq 1 < seq 2)
        await rawDb.insert('route', {
          'route_uid': 'KMB:41M:O:1', 'operator': 'KMB', 'mode': 'BUS',
          'route_code': '41M', 'bound': 'O', 'svc_type': '1', 'is_joint_op': 0,
          'orig_zh': '荃灣站', 'orig_en': 'Tsuen Wan Station', 'dest_zh': '青衣邨',
          'dest_en': 'Ching Yi', 'active': 1, 'source_id': 'test',
        });
        await rawDb.insert('route_stop', {'route_uid': 'KMB:41M:O:1', 'stop_uid': 'TW:BUS', 'seq': 1});
        await rawDb.insert('route_stop', {'route_uid': 'KMB:41M:O:1', 'stop_uid': 'KMB:START', 'seq': 2});

        // TML terminating at 屯門站
        await rawDb.insert('route', {
          'route_uid': 'MTR:TML:I:1', 'operator': 'MTR', 'mode': 'MTR',
          'route_code': 'TML', 'bound': 'I', 'svc_type': '1', 'is_joint_op': 0,
          'orig_zh': '烏溪沙', 'orig_en': 'Wu Kai Sha', 'dest_zh': '屯門',
          'dest_en': 'Tuen Mun', 'active': 1, 'source_id': 'test',
        });
        await rawDb.insert('route_stop', {'route_uid': 'MTR:TML:I:1', 'stop_uid': 'MTR:STH', 'seq': 1});
        await rawDb.insert('route_stop', {'route_uid': 'MTR:TML:I:1', 'stop_uid': 'MTR:TUM', 'seq': 2});

        // 506-1 terminating at 屯門站
        await rawDb.insert('route', {
          'route_uid': 'LRTFeeder:506:I:1', 'operator': 'LRTFeeder', 'mode': 'BUS',
          'route_code': '506', 'bound': 'I', 'svc_type': '1', 'is_joint_op': 0,
          'orig_zh': '屯門碼頭', 'orig_en': 'Tuen Mun Ferry Pier', 'dest_zh': '屯門站',
          'dest_en': 'Tuen Mun Station', 'active': 1, 'source_id': 'test',
        });
        await rawDb.insert('route_stop', {'route_uid': 'LRTFeeder:506:I:1', 'stop_uid': 'TM:PIER', 'seq': 1});
        await rawDb.insert('route_stop', {'route_uid': 'LRTFeeder:506:I:1', 'stop_uid': 'MTR:TUM', 'seq': 2});

        // Circular route ending at TW:BUS (MUST be kept!)
        await rawDb.insert('route', {
          'route_uid': 'KMB:235:O:1', 'operator': 'KMB', 'mode': 'BUS',
          'route_code': '235', 'bound': 'O', 'svc_type': '1', 'is_joint_op': 0,
          'orig_zh': '荃灣站', 'orig_en': 'Tsuen Wan', 'dest_zh': '安蔭（循環線）',
          'dest_en': 'On Yam (Circular)', 'active': 1, 'source_id': 'test',
        });
        await rawDb.insert('route_stop', {'route_uid': 'KMB:235:O:1', 'stop_uid': 'TW:BUS', 'seq': 2});
        await rawDb.close();

        final bytes = await File(dbPath).readAsBytes();
        final mgr = DatabaseManager(
          dbFactory: databaseFactoryFfi,
          rootDirectory: Directory('${dir.path}/app'),
          seedBytesLoader: () async => bytes,
        );
        await mgr.initialize();
        try {
          final repo = TransitRepository(mgr);
          final res = await repo.getServingRoutesForStops(
            const ['TW:BUS', 'MTR:TUM'],
            excludeTerminating: true,
          );
          final twUids = (res['TW:BUS'] ?? const []).map((r) => r.routeUid).toList();
          final tmUids = (res['MTR:TUM'] ?? const []).map((r) => r.routeUid).toList();

          expect(twUids, isNot(contains('KMB:41M:I:1')));
          expect(twUids, contains('KMB:41M:O:1'));
          expect(twUids, contains('KMB:235:O:1'));
          expect(tmUids, isNot(contains('MTR:TML:I:1')));
          expect(tmUids, isNot(contains('LRTFeeder:506:I:1')));
        } finally {
          await mgr.close();
        }
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('UI-WIRE-1 Item 4: BBI sheet badge tap-through', () {
    testWidgets('tapping counterpart route badge triggers onTapRoute callback', (tester) async {
      BbiQueryEntry? tapped;
      const entry = BbiQueryEntry(
        direction: BbiQueryDirection.outbound,
        counterpartOperatorCode: 'KMB',
        counterpartRouteCode: '235',
        counterpartDestZh: '北葵涌街市',
        transferStopNameZh: '眾安街',
        isFreeSecondLeg: true,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: BbiQuerySheet(
              routeCode: '58M',
              operatorCode: 'KMB',
              entries: const [entry],
              onTapRoute: (e) => tapped = e,
            ),
          ),
        ),
      );

      final badgeFinder = find.byKey(const Key('bbi_badge_outbound_KMB_235_0'));
      expect(badgeFinder, findsOneWidget);
      await tester.tap(badgeFinder);
      await tester.pump();
      expect(tapped?.counterpartRouteCode, equals('235'));
      expect(tapped?.counterpartOperatorCode, equals('KMB'));
    });
  });

  group('UI-WIRE-1 Item 6: Chinese-only PlaceResult display', () {
    test('prefers Chinese-only displayName and falls back to English only when absent', () {
      const both = PlaceResult(
        id: 'p1',
        nameEn: 'TSUEN KING GARDEN',
        nameZh: '荃景花園',
        addressEn: 'Tsuen Wan',
        addressZh: '荃灣',
        districtEn: 'Tsuen Wan',
        districtZh: '荃灣',
        lat: 22.37,
        lon: 114.11,
        sourceId: 'dpo_als_lookup',
        sourceLabel: 'DPO ALS',
      );
      const enOnly = PlaceResult(
        id: 'p2',
        nameEn: 'IFC Mall',
        nameZh: '',
        addressEn: 'Central',
        addressZh: '',
        districtEn: 'Central',
        districtZh: '',
        lat: 22.28,
        lon: 114.15,
        sourceId: 'dpo_als_lookup',
        sourceLabel: 'DPO ALS',
      );
      expect(both.displayName, equals('荃景花園'));
      expect(enOnly.displayName, equals('IFC Mall'));
    });
  });

  group('UI-WIRE-1 Addendum 2: Place Search Destination-Category Allowlist', () {
    test('excludes AED / equipment POIs on BOTH LandsD and ALS while keeping allowlisted destinations', () {
      final landsdBody = jsonEncode([
        {
          'x': 834000.0,
          'y': 820000.0,
          'nameZH': '自動心臟除顫器 - FOYER/InPARK',
          'nameEN': 'AED - FOYER/InPARK',
          'addressZH': '九龍塘',
          'addressEN': 'Kowloon Tong',
          'districtZH': '九龍城區',
          'districtEN': 'Kowloon City',
        },
        {
          'x': 834100.0,
          'y': 820100.0,
          'nameZH': '伊利沙伯醫院',
          'nameEN': 'Queen Elizabeth Hospital',
          'addressZH': '加士居道30號',
          'addressEN': '30 Gascoigne Road',
          'districtZH': '油尖旺區',
          'districtEN': 'Yau Tsim Mong',
        },
        {
          'x': 834200.0,
          'y': 820200.0,
          'nameZH': '香港中央圖書館',
          'nameEN': 'Hong Kong Central Library',
          'addressZH': '銅鑼灣',
          'addressEN': 'Causeway Bay',
          'districtZH': '灣仔區',
          'districtEN': 'Wan Chai',
        },
        {
          'x': 834300.0,
          'y': 820300.0,
          'nameZH': '北葵涌街市',
          'nameEN': 'North Kwai Chung Market',
          'addressZH': '葵涌',
          'addressEN': 'Kwai Chung',
          'districtZH': '葵青區',
          'districtEN': 'Kwai Tsing',
        },
      ]);
      final landsdRes = PlaceSearchService.parseLandsdJson(landsdBody);
      expect(landsdRes.map((p) => p.nameZh), isNot(contains(contains('除顫器'))));
      expect(landsdRes.map((p) => p.nameZh), containsAll(['伊利沙伯醫院', '香港中央圖書館', '北葵涌街市']));

      final alsBody = jsonEncode({
        'SuggestedAddress': [
          {
            'Address': {
              'PremisesAddress': {
                'GeoAddress': 'AED1',
                'GeospatialInformation': {'Latitude': 22.31, 'Longitude': 114.17},
                'EngPremisesAddress': {'BuildingName': 'AED - iPlace'},
                'ChiPremisesAddress': {'BuildingName': '自動心臟除顫器 - iPlace'},
              },
            },
          },
          {
            'Address': {
              'PremisesAddress': {
                'GeoAddress': 'MALL1',
                'GeospatialInformation': {'Latitude': 22.285, 'Longitude': 114.158},
                'EngPremisesAddress': {'BuildingName': 'IFC Mall'},
                'ChiPremisesAddress': {'BuildingName': '國際金融中心商場'},
              },
            },
          },
        ],
      });
      final alsRes = PlaceSearchService.parseAlsJson(alsBody);
      expect(alsRes.length, equals(1));
      expect(alsRes.first.nameZh, equals('國際金融中心商場'));

      expect(
        classifyPlaceDestination(nameZh: '自動心臟除顫器', nameEn: 'AED'),
        equals(PlaceDestinationCategory.excludedFacility),
      );
      expect(
        classifyPlaceDestination(nameZh: '荃景花園', nameEn: 'TSUEN KING GARDEN'),
        equals(PlaceDestinationCategory.park),
      );
      expect(
        classifyPlaceDestination(nameZh: '廣明苑', nameEn: 'Kwong Ming Court'),
        equals(PlaceDestinationCategory.housingEstate),
      );
    });
  });
}
