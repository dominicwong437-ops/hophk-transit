// BBI-Q real DB-backed integration acceptance tests covering:
// (a) KMB 48X outbound contains 39M (fixed_off, 420c -> 減 $4.2, window_min = 150)
// (b) KMB 48X inbound contains 39M -> 48X
// (c) Route with rules but zero match for searched counterpart shows distinct
//     audited-none state (找不到符合條件的路線), NOT 暫未有已核實資料
// (d) route_name_match row survives BbiMatchMethod.parse and displays properly
// Plus: legacy_code_map, unresolved_name exclusion count, any_stop -> 任何車站,
// all 6 live discount_type written-TC labels, and RouteDetailScreen async load.

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/routing/bbi_engine.dart';
import 'package:hophk_transit/routing/bbi_query.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/bbi_query_sheet.dart';

class _TestDbManager extends DatabaseManager {
  _TestDbManager(this._db);
  final Database _db;

  @override
  Database get database => _db;

  @override
  bool get isInitialized => true;
}

Future<Database> _createBbiFixtureDb() async {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
  await db.execute('''
    CREATE TABLE stop (
      stop_uid TEXT PRIMARY KEY,
      name_zh TEXT,
      name_en TEXT
    );
  ''');
  await db.execute('''
    CREATE TABLE stop_group (
      group_id TEXT PRIMARY KEY,
      name_zh TEXT,
      name_en TEXT
    );
  ''');
  await db.execute('''
    CREATE TABLE route (
      route_uid TEXT PRIMARY KEY,
      operator TEXT NOT NULL,
      route_code TEXT NOT NULL,
      bound TEXT,
      dest_zh TEXT,
      dest_en TEXT
    );
  ''');
  await db.execute('''
    CREATE TABLE bbi_source_meta (
      meta_id INTEGER PRIMARY KEY,
      source_id TEXT NOT NULL,
      confidence TEXT NOT NULL,
      source_url TEXT,
      rev_id TEXT,
      fetched_at TEXT NOT NULL,
      recheck_after TEXT NOT NULL
    );
  ''');
  await db.execute('''
    CREATE TABLE bbi_text (
      text_id INTEGER PRIMARY KEY,
      text TEXT NOT NULL UNIQUE
    );
  ''');
  await db.execute('''
    CREATE TABLE bbi_rule (
      id INTEGER PRIMARY KEY,
      meta_id INTEGER NOT NULL REFERENCES bbi_source_meta(meta_id),
      scheme_text_id INTEGER REFERENCES bbi_text(text_id),
      from_op TEXT NOT NULL,
      from_route TEXT NOT NULL,
      from_bound TEXT,
      to_op TEXT NOT NULL,
      to_route TEXT NOT NULL,
      to_bound TEXT,
      interchange_stop_uid TEXT,
      interchange_group_id TEXT,
      interchange_name TEXT,
      match_method TEXT NOT NULL,
      window_min INTEGER NOT NULL,
      discount_type TEXT NOT NULL,
      amount_cents INTEGER,
      discount_order TEXT NOT NULL,
      adult_octopus_only INTEGER NOT NULL DEFAULT 1,
      max_successive INTEGER NOT NULL DEFAULT 1,
      raw_text_id INTEGER NOT NULL REFERENCES bbi_text(text_id),
      effective_from TEXT,
      effective_to TEXT
    );
  ''');

  // Stops (including operator prefix & parenthetical to verify cleaning).
  await db.insert('stop', {
    'stop_uid': 'KMB:STOP_TSW',
    'name_zh': '[KMB] 荃灣站巴士總站',
    'name_en': 'Tsuen Wan Station',
  });
  await db.insert('stop', {
    'stop_uid': 'KMB:STOP_SHT',
    'name_zh': '沙田市中心',
    'name_en': 'Sha Tin Central',
  });
  await db.insert('stop', {
    'stop_uid': 'KMB:STOP_LGC',
    'name_zh': '城門隧道轉車站',
    'name_en': 'Shing Mun Tunnels Bus-Bus Interchange',
  });

  // Routes for counterpart destination derivation.
  await db.insert('route', {
    'route_uid': 'KMB:39M:O:1',
    'operator': 'KMB',
    'route_code': '39M',
    'bound': 'O',
    'dest_zh': '荃威花園',
    'dest_en': 'Allway Gardens',
  });
  await db.insert('route', {
    'route_uid': 'KMB:48X:O:1',
    'operator': 'KMB',
    'route_code': '48X',
    'bound': 'O',
    'dest_zh': '灣景花園',
    'dest_en': 'Bayview Garden',
  });
  await db.insert('route', {
    'route_uid': 'KMB:46X:O:1',
    'operator': 'KMB',
    'route_code': '46X',
    'bound': 'O',
    'dest_zh': '顯徑',
    'dest_en': 'Hin Keng',
  });
  await db.insert('route', {
    'route_uid': 'KMB:47X:O:1',
    'operator': 'KMB',
    'route_code': '47X',
    'bound': 'O',
    'dest_zh': '秦石',
    'dest_en': 'Chun Shek',
  });

  // Metadata + raw text.
  await db.insert('bbi_source_meta', {
    'meta_id': 1,
    'source_id': 'kmb_bbi_f1',
    'confidence': 'operator_web',
    'source_url': 'https://www.kmb.hk/storage/BBI_routeF1.js',
    'rev_id': 'r1',
    'fetched_at': '2026-12-29T00:00:00Z',
    'recheck_after': '2027-01-28',
  });
  await db.insert('bbi_text', {'text_id': 1, 'text': '減 \$4.2'});
  await db.insert('bbi_text', {'text_id': 2, 'text': '免費'});
  await db.insert('bbi_text', {'text_id': 3, 'text': 'KMB-SMT'});

  // (a) Outbound 48X -> 39M: fixed_off 420c, 150 min, route_name_match (interchange_name NULL).
  await db.insert('bbi_rule', {
    'id': 1,
    'meta_id': 1,
    'scheme_text_id': 3,
    'from_op': 'KMB',
    'from_route': '48X',
    'from_bound': 'O',
    'to_op': 'KMB',
    'to_route': '39M',
    'to_bound': 'O',
    'interchange_stop_uid': 'KMB:STOP_TSW',
    'interchange_group_id': null,
    'interchange_name': null,
    'match_method': 'route_name_match',
    'window_min': 150,
    'discount_type': 'fixed_off',
    'amount_cents': 420,
    'discount_order': 'before_concession',
    'adult_octopus_only': 1,
    'max_successive': 1,
    'raw_text_id': 1,
  });

  // (b) Inbound 39M -> 48X: free, 150 min, legacy_code_map (interchange_name NULL).
  await db.insert('bbi_rule', {
    'id': 2,
    'meta_id': 1,
    'scheme_text_id': 3,
    'from_op': 'KMB',
    'from_route': '39M',
    'from_bound': 'O',
    'to_op': 'KMB',
    'to_route': '48X',
    'to_bound': 'O',
    'interchange_stop_uid': 'KMB:STOP_LGC',
    'interchange_group_id': null,
    'interchange_name': null,
    'match_method': 'legacy_code_map',
    'window_min': 150,
    'discount_type': 'free',
    'amount_cents': null,
    'discount_order': 'before_concession',
    'adult_octopus_only': 1,
    'max_successive': 1,
    'raw_text_id': 2,
  });

  // any_stop outbound rule.
  await db.insert('bbi_rule', {
    'id': 3,
    'meta_id': 1,
    'scheme_text_id': 3,
    'from_op': 'KMB',
    'from_route': '48X',
    'from_bound': 'O',
    'to_op': 'KMB',
    'to_route': '46X',
    'to_bound': 'O',
    'interchange_stop_uid': null,
    'interchange_group_id': null,
    'interchange_name': null,
    'match_method': 'any_stop',
    'window_min': 150,
    'discount_type': 'combined_cap',
    'amount_cents': 1100,
    'discount_order': 'before_concession',
    'adult_octopus_only': 1,
    'max_successive': 1,
    'raw_text_id': 1,
  });

  // unresolved_name row (MUST be excluded and counted).
  await db.insert('bbi_rule', {
    'id': 4,
    'meta_id': 1,
    'scheme_text_id': null,
    'from_op': 'KMB',
    'from_route': '48X',
    'from_bound': 'O',
    'to_op': 'KMB',
    'to_route': '47X',
    'to_bound': 'O',
    'interchange_stop_uid': null,
    'interchange_group_id': null,
    'interchange_name': '未知轉車站',
    'match_method': 'unresolved_name',
    'window_min': 90,
    'discount_type': 'fixed_off',
    'amount_cents': 420,
    'discount_order': 'before_concession',
    'adult_octopus_only': 1,
    'max_successive': 1,
    'raw_text_id': 1,
  });

  return db;
}

void main() {
  test('BbiMatchMethod.parse supports route_name_match and legacy_code_map', () {
    expect(BbiMatchMethod.parse('route_name_match'), BbiMatchMethod.routeNameMatch);
    expect(BbiMatchMethod.parse('legacy_code_map'), BbiMatchMethod.legacyCodeMap);
    expect(BbiMatchMethod.parse('unresolved_name'), BbiMatchMethod.unresolvedName);
    expect(BbiMatchMethod.parse('unknown_future_method'), isNull);
  });

  test('All 6 live discount_type values map to written Traditional Chinese labels', () {
    final labels = <BbiDiscountType, String>{
      BbiDiscountType.free: formatBbiDiscountBucketLabel(discountType: BbiDiscountType.free),
      BbiDiscountType.fixedOff: formatBbiDiscountBucketLabel(discountType: BbiDiscountType.fixedOff, amountCents: 420),
      BbiDiscountType.combinedCap: formatBbiDiscountBucketLabel(discountType: BbiDiscountType.combinedCap, amountCents: 1100),
      BbiDiscountType.secondCap: formatBbiDiscountBucketLabel(discountType: BbiDiscountType.secondCap, amountCents: 350),
      BbiDiscountType.payDifference: formatBbiDiscountBucketLabel(discountType: BbiDiscountType.payDifference),
      BbiDiscountType.rebate: formatBbiDiscountBucketLabel(discountType: BbiDiscountType.rebate, amountCents: 200),
    };
    expect(labels[BbiDiscountType.free], '次程免費');
    expect(labels[BbiDiscountType.fixedOff], '減 \$4.2');
    expect(labels[BbiDiscountType.combinedCap], '兩程合計 \$11.0');
    expect(labels[BbiDiscountType.secondCap], '次程 \$3.5');
    expect(labels[BbiDiscountType.payDifference], '補差額');
    expect(labels[BbiDiscountType.rebate], '回贈 \$2.0');

    final colloquials = RegExp(r'[唔嘅喺咗啲]');
    for (final v in labels.values) {
      expect(colloquials.hasMatch(v), isFalse, reason: 'Unexpected colloquial char in $v');
    }
  });

  testWidgets('BBI-Q DB-backed acceptance: (a)(b)(c)(d) via RouteDetailScreen async load', (tester) async {
    final db = (await tester.runAsync(() => _createBbiFixtureDb()))!;
    addTearDown(() => db.close());
    final repo = TransitRepository(_TestDbManager(db));

    // Verify query layer directly first.
    final result = (await tester.runAsync(
      () => repo.queryBbiForRoute(operatorCode: 'KMB', routeCode: '48X'),
    ))!;
    expect(result.tableAvailable, isTrue);
    expect(result.excludedUnresolvedCount, 1);

    // (a) Outbound 48X -> 39M (fixed_off 420c, 150 min, route_name_match cleaned stop name)
    final out39m = result.entries.firstWhere(
      (e) => e.direction == BbiQueryDirection.outbound && e.counterpartRouteCode == '39M',
    );
    expect(out39m.discountType, BbiDiscountType.fixedOff);
    expect(out39m.discountCents, 420);
    expect(out39m.bucketLabel, '減 \$4.2');
    expect(out39m.windowMinutes, 150);
    expect(out39m.conditionLabels, containsAll(['150 分鐘內', '成人八達通']));
    expect(out39m.transferStopNameZh, '荃灣站'); // prefix + parenthetical + terminus stripped
    expect(out39m.counterpartDestZh, '荃威花園');

    // (b) Inbound 39M -> 48X (free, legacy_code_map resolved stop name)
    final in39m = result.entries.firstWhere(
      (e) => e.direction == BbiQueryDirection.inbound && e.counterpartRouteCode == '39M',
    );
    expect(in39m.discountType, BbiDiscountType.free);
    expect(in39m.bucketLabel, '次程免費');
    expect(in39m.transferStopNameZh, '城門隧道轉車站');

    // any_stop -> 任何車站
    final out46x = result.entries.firstWhere(
      (e) => e.direction == BbiQueryDirection.outbound && e.counterpartRouteCode == '46X',
    );
    expect(out46x.transferStopNameZh, '任何車站');
    expect(out46x.bucketLabel, '兩程合計 \$11.0');

    // unresolved_name (47X) excluded from display
    expect(result.entries.any((e) => e.counterpartRouteCode == '47X'), isFalse);

    // Pump real RouteDetailScreen WITHOUT injecting bbiEntries (production path).
    const detail = RouteDetail(
      route: TransitRoute(
        routeUid: 'KMB:48X:O:1',
        operatorCode: 'KMB',
        mode: 'BUS',
        routeCode: '48X',
        bound: 'O',
        svcType: '1',
        origEn: 'Wo Che',
        destEn: 'Bayview Garden',
        origZh: '禾輋',
        destZh: '灣景花園',
        isJointOp: false,
      ),
      stops: [
        RouteStopEntry(
          routeUid: 'KMB:48X:O:1',
          seq: 1,
          hasEta: false,
          stop: TransitStop(
            stopUid: 'KMB:STOP_SHT',
            operatorCode: 'KMB',
            mode: 'BUS',
            stopCode: 'SHT',
            nameEn: 'Sha Tin Central',
            nameZh: '沙田市中心',
            lat: 22.382,
            lon: 114.188,
          ),
        ),
      ],
      siblingDirections: [],
      minFareCents: 1010,
      maxFareCents: 1010,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: RouteDetailScreen(
          initialRouteUid: 'KMB:48X:O:1',
          repository: repo,
          etaCoordinator: EtaCoordinator(),
          initialDetail: detail,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // Open BBI sheet -> loads asynchronously from real SQLite DB.
    await tester.tap(find.byKey(const Key('route_detail_bbi_entry_btn')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 50));
      if (find.text('39M').evaluate().isNotEmpty) break;
    }

    // (a) + (d): route_name_match 39M row renders in outbound view with 減 $4.2 and cleaned stop name.
    expect(find.byKey(const Key('bbi_query_sheet')), findsOneWidget);
    expect(find.byKey(const Key('bbi_unverified_notice')), findsNothing);
    expect(find.text('39M'), findsOneWidget);
    expect(find.text('減 \$4.2'), findsWidgets);
    expect(find.textContaining('於 荃灣站 轉乘'), findsOneWidget);
    expect(find.textContaining('於 任何車站 轉乘'), findsOneWidget);
    expect(find.text('47X'), findsNothing); // unresolved_name excluded

    // (b): Toggle to inbound -> 39M -> 48X renders with 次程免費.
    await tester.tap(find.byKey(const Key('bbi_toggle_inbound')));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('39M'), findsOneWidget);
    expect(find.text('次程免費'), findsWidgets);
    expect(find.textContaining('於 城門隧道轉車站 轉乘'), findsOneWidget);

    // (c): Search for a non-matching counterpart -> distinct audited-none state (NOT 暫未有已核實資料).
    await tester.enterText(find.byKey(const Key('bbi_search_field')), 'ZZ99');
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('找不到符合條件的路線'), findsOneWidget);
    expect(find.byKey(const Key('bbi_unverified_notice')), findsNothing);
  });
}
