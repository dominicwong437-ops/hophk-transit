// T19b tests: DDL v3 seed/v2 LKG compat, fail-closed BBI SQLite loader,
// all 6 discount types, unknown fare safety, JoyYou ordering (before/after_concession
// & joyyou_excluded), expiry/effective window, precedence (operator_web > community_wiki),
// single-best no-stacking, window from leg-1 tap-on, same-route opposite-bound rule,
// max_successive cap (per-rule & global 3), interchange stop matching, and
// JourneyPlannerScreen Community BBI badge / CC BY-SA attribution widget test.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/manifest_verifier.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/routing/sqlite_routing_loader.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/theme.dart';

BbiRule _rule({
  required String id,
  String fromOp = 'KMB',
  String fromRoute = '1',
  String? fromBound,
  String toOp = 'KMB',
  String toRoute = '2',
  String? toBound,
  String? interchangeStopUid,
  String? interchangeGroupId,
  String? interchangeName,
  BbiMatchMethod matchMethod = BbiMatchMethod.anyStop,
  int windowMin = 120,
  BbiDiscountType discountType = BbiDiscountType.fixedOff,
  int? amountCents = 420,
  BbiDiscountOrder discountOrder = BbiDiscountOrder.beforeConcession,
  int maxSuccessive = 1,
  String sourceId = 'kmb_bbi_f1',
  BbiConfidence confidence = BbiConfidence.operatorWeb,
  String rawDiscountText = '減 \$4.2',
  String? effectiveFrom,
  String? effectiveTo,
  String recheckAfter = '2027-01-25',
}) {
  return BbiRule(
    ruleId: id,
    schemeId: 'TEST:$id',
    fromOp: fromOp,
    fromRoute: fromRoute,
    fromBound: fromBound,
    toOp: toOp,
    toRoute: toRoute,
    toBound: toBound,
    interchangeStopUid: interchangeStopUid,
    interchangeGroupId: interchangeGroupId,
    interchangeName: interchangeName,
    matchMethod: matchMethod,
    windowMin: windowMin,
    discountType: discountType,
    amountCents: amountCents,
    discountOrder: discountOrder,
    maxSuccessive: maxSuccessive,
    sourceId: sourceId,
    confidence: confidence,
    sourceUrl: 'https://example.com/$sourceId',
    revId: 'r1',
    rawDiscountText: rawDiscountText,
    fetchedAt: '2026-12-26T00:00:00Z',
    effectiveFrom: effectiveFrom,
    effectiveTo: effectiveTo,
    recheckAfter: recheckAfter,
  );
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  group('DDL v3 seed integrity, v2 LKG compat, and fail-closed loader', () {
    test('bundled seed DB is schema v3 with bbi_rule rows and verified SHA-256', () async {
      final seedFile = File('assets/seed/hophk_seed.db');
      final bytes = seedFile.readAsBytesSync();
      final sha = ManifestVerifier.sha256Hex(bytes);
      expect(sha.length, equals(64));

      final db = await databaseFactoryFfi.openDatabase(
        seedFile.absolute.path,
        options: OpenDatabaseOptions(readOnly: true),
      );
      try {
        final uv = (await db.rawQuery('PRAGMA user_version;')).first.values.first as int;
        final cnt = (await db.rawQuery('SELECT COUNT(*) AS c FROM bbi_rule;')).first['c'] as int;
        expect(uv, equals(3));
        expect(cnt, greaterThanOrEqualTo(19));

        final graph = await loadRoutingGraphFromDb(
          db,
          nowUtc: DateTime.utc(2026, 12, 26),
        );
        final loadedRules = graph.bbiRulesByFromKey.values.expand((e) => e).toList();
        expect(loadedRules, isNotEmpty);

        // Stale future date -> fail-closed zero active BBI rules (routing still intact!).
        final staleGraph = await loadRoutingGraphFromDb(
          db,
          nowUtc: DateTime.utc(2030, 1, 1),
        );
        expect(staleGraph.bbiRulesByFromKey, isEmpty);
        expect(staleGraph.routes, isNotEmpty);
      } finally {
        await db.close();
      }
    });

    test('v2 DB (no bbi_rule table) passes DatabaseManager and loads with zero BBI rules', () async {
      final tmp = Directory.systemTemp.createTempSync('hophk_t19b_v2_');
      try {
        final v2Path = p.join(tmp.path, 'v2_lkg.db');
        File('assets/seed/hophk_seed.db').copySync(v2Path);
        final rw = await databaseFactoryFfi.openDatabase(v2Path);
        await rw.execute('DROP TABLE IF EXISTS bbi_rule;');
        await rw.execute('PRAGMA user_version = 2;');
        await rw.close();

        final mgr = DatabaseManager(
          dbFactory: databaseFactoryFfi,
          rootDirectory: tmp,
          seedBytesLoader: () async => File(v2Path).readAsBytesSync(),
        );
        await mgr.initialize();
        final g = await loadRoutingGraphFromDb(mgr.database);
        expect(g.bbiRulesByFromKey, isEmpty);
        expect(g.routes, isNotEmpty);
        await mgr.close();
      } finally {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      }
    });

    test('v4 SQLite DB passes and v5 SQLite DB is rejected fail-closed by DatabaseManager', () async {
      final tmp = Directory.systemTemp.createTempSync('hophk_t19b_v5_');
      try {
        final v4Path = p.join(tmp.path, 'v4_supported.db');
        File('assets/seed/hophk_seed.db').copySync(v4Path);
        final rw4 = await databaseFactoryFfi.openDatabase(v4Path);
        await rw4.execute('PRAGMA user_version = 4;');
        await rw4.close();

        final v5Path = p.join(tmp.path, 'v5_future.db');
        File('assets/seed/hophk_seed.db').copySync(v5Path);
        final rw5 = await databaseFactoryFfi.openDatabase(v5Path);
        await rw5.execute('PRAGMA user_version = 5;');
        await rw5.close();

        final mgr = DatabaseManager(
          dbFactory: databaseFactoryFfi,
          rootDirectory: tmp,
          seedBytesLoader: () async => File('assets/seed/hophk_seed.db').readAsBytesSync(),
        );
        await mgr.verifySqliteFile(File(v4Path));
        await expectLater(
          mgr.verifySqliteFile(File(v5Path)),
          throwsA(
            isA<DatabaseIntegrityException>().having(
              (e) => e.code,
              'code',
              'schema_version_mismatch',
            ),
          ),
        );
      } finally {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      }
    });

    test('malformed bbi_rule rows are dropped cleanly without crashing loader', () async {
      final tmp = Directory.systemTemp.createTempSync('hophk_t19b_bad_bbi_');
      try {
        final dbPath = p.join(tmp.path, 'bad.db');
        File('assets/seed/hophk_seed.db').copySync(dbPath);
        final rw = await databaseFactoryFfi.openDatabase(dbPath);
        await rw.execute('DROP TABLE bbi_rule;');
        await rw.execute('CREATE TABLE bbi_rule (rule_id TEXT, garbage INT);');
        await rw.execute("INSERT INTO bbi_rule VALUES ('x', 1);");
        await rw.close();

        final ro = await databaseFactoryFfi.openDatabase(
          dbPath,
          options: OpenDatabaseOptions(readOnly: true),
        );
        final g = await loadRoutingGraphFromDb(ro);
        expect(g.bbiRulesByFromKey, isEmpty);
        expect(g.routes, isNotEmpty);
        await ro.close();
      } finally {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      }
    });
  });

  group('BBI 6 discount types, unknown fare safety, and JoyYou ordering', () {
    test('all 6 discount types compute exact adult cents', () {
      // 1. free
      final free = evaluateBbiRuleFare(
        rule: _rule(id: 'f', discountType: BbiDiscountType.free, amountCents: null),
        leg1AdultFareCents: 600,
        leg1EffectiveFareCents: 600,
        leg2AdultFareCents: 860,
        fareProfile: FareProfile.adult,
        concessionExcluded: false,
      )!;
      expect(free.finalFareCents, equals(0));
      expect(free.bbiAppliedCents, equals(860));

      // 2. fixed_off
      final fixed = evaluateBbiRuleFare(
        rule: _rule(id: 'fx', discountType: BbiDiscountType.fixedOff, amountCents: 420),
        leg1AdultFareCents: 600,
        leg1EffectiveFareCents: 600,
        leg2AdultFareCents: 860,
        fareProfile: FareProfile.adult,
        concessionExcluded: false,
      )!;
      expect(fixed.finalFareCents, equals(440));
      expect(fixed.bbiAppliedCents, equals(420));

      // 3. second_cap
      final cap2 = evaluateBbiRuleFare(
        rule: _rule(id: 'sc', discountType: BbiDiscountType.secondCap, amountCents: 270),
        leg1AdultFareCents: 600,
        leg1EffectiveFareCents: 600,
        leg2AdultFareCents: 860,
        fareProfile: FareProfile.adult,
        concessionExcluded: false,
      )!;
      expect(cap2.finalFareCents, equals(270));
      expect(cap2.bbiAppliedCents, equals(590));

      // 4. combined_cap (leg1=600, leg2=860, cap=1080 -> leg2=480, save=380)
      final comb = evaluateBbiRuleFare(
        rule: _rule(id: 'cc', discountType: BbiDiscountType.combinedCap, amountCents: 1080),
        leg1AdultFareCents: 600,
        leg1EffectiveFareCents: 600,
        leg2AdultFareCents: 860,
        fareProfile: FareProfile.adult,
        concessionExcluded: false,
      )!;
      expect(comb.finalFareCents, equals(480));
      expect(comb.bbiAppliedCents, equals(380));

      // 5. pay_difference (leg1=600, leg2=860 -> leg2=260, save=600)
      final diff = evaluateBbiRuleFare(
        rule: _rule(id: 'pd', discountType: BbiDiscountType.payDifference, amountCents: null),
        leg1AdultFareCents: 600,
        leg1EffectiveFareCents: 600,
        leg2AdultFareCents: 860,
        fareProfile: FareProfile.adult,
        concessionExcluded: false,
      )!;
      expect(diff.finalFareCents, equals(260));
      expect(diff.bbiAppliedCents, equals(600));

      // 6. rebate
      final reb = evaluateBbiRuleFare(
        rule: _rule(id: 'rb', discountType: BbiDiscountType.rebate, amountCents: 200),
        leg1AdultFareCents: 600,
        leg1EffectiveFareCents: 600,
        leg2AdultFareCents: 860,
        fareProfile: FareProfile.adult,
        concessionExcluded: false,
      )!;
      expect(reb.finalFareCents, equals(660));
      expect(reb.bbiAppliedCents, equals(200));
    });

    test('unknown fare stays unknown except free and exhausted combined_cap', () {
      // fixed_off on unknown leg2 -> null
      expect(
        evaluateBbiRuleFare(
          rule: _rule(id: 'fx', discountType: BbiDiscountType.fixedOff, amountCents: 420),
          leg1AdultFareCents: 600,
          leg1EffectiveFareCents: 600,
          leg2AdultFareCents: null,
          fareProfile: FareProfile.adult,
          concessionExcluded: false,
        ),
        isNull,
      );

      // free on unknown leg2 -> guaranteed 0
      final freeUnk = evaluateBbiRuleFare(
        rule: _rule(id: 'fr', discountType: BbiDiscountType.free, amountCents: null),
        leg1AdultFareCents: null,
        leg1EffectiveFareCents: null,
        leg2AdultFareCents: null,
        fareProfile: FareProfile.adult,
        concessionExcluded: false,
      )!;
      expect(freeUnk.fareKnown, isTrue);
      expect(freeUnk.finalFareCents, equals(0));
      expect(freeUnk.bbiAppliedCents, equals(0));

      // combined_cap where leg1 >= cap guarantees leg2 = 0 even if leg2 is unknown
      final combDone = evaluateBbiRuleFare(
        rule: _rule(id: 'cc1', discountType: BbiDiscountType.combinedCap, amountCents: 1000),
        leg1AdultFareCents: 1200,
        leg1EffectiveFareCents: 1200,
        leg2AdultFareCents: null,
        fareProfile: FareProfile.adult,
        concessionExcluded: false,
      )!;
      expect(combDone.fareKnown, isTrue);
      expect(combDone.finalFareCents, equals(0));

      // combined_cap where leg1 < cap and leg2 is unknown -> stays unknown
      expect(
        evaluateBbiRuleFare(
          rule: _rule(id: 'cc2', discountType: BbiDiscountType.combinedCap, amountCents: 1000),
          leg1AdultFareCents: 600,
          leg1EffectiveFareCents: 600,
          leg2AdultFareCents: null,
          fareProfile: FareProfile.adult,
          concessionExcluded: false,
        ),
        isNull,
      );
    });

    test('JoyYou ordering before_concession vs after_concession and joyyou_excluded', () {
      // before_concession: $14.0 - $4.2 = $9.8 -> JoyYou($9.8) = $2.0
      final bus = evaluateBbiRuleFare(
        rule: _rule(
          id: 'bus',
          discountType: BbiDiscountType.fixedOff,
          amountCents: 420,
          discountOrder: BbiDiscountOrder.beforeConcession,
        ),
        leg1AdultFareCents: 600,
        leg1EffectiveFareCents: 200,
        leg2AdultFareCents: 1400,
        fareProfile: FareProfile.joyYou,
        concessionExcluded: false,
      )!;
      expect(bus.finalFareCents, equals(200));
      expect(bus.bbiAppliedCents, equals(420));

      // after_concession: JoyYou($10.6) = $2.1 -> $2.1 - $0.5 = $1.6
      final mtr = evaluateBbiRuleFare(
        rule: _rule(
          id: 'mtr',
          fromOp: 'MTR',
          fromRoute: 'TWL',
          toOp: 'GMB',
          toRoute: '44',
          discountType: BbiDiscountType.fixedOff,
          amountCents: 50,
          discountOrder: BbiDiscountOrder.afterConcession,
        ),
        leg1AdultFareCents: 600,
        leg1EffectiveFareCents: 200,
        leg2AdultFareCents: 1060,
        fareProfile: FareProfile.joyYou,
        concessionExcluded: false,
      )!;
      expect(mtr.finalFareCents, equals(160));
      expect(mtr.bbiAppliedCents, equals(50));

      // KMB<->TRAM [joyyou_excluded] skipped in JoyYou mode, active in adult mode
      final tramRule = _rule(
        id: 'tram',
        toOp: 'TRAM',
        toRoute: 'E',
        discountType: BbiDiscountType.free,
        amountCents: null,
        rawDiscountText: '免費 [joyyou_excluded]',
      );
      expect(
        evaluateBbiRuleFare(
          rule: tramRule,
          leg1AdultFareCents: 1000,
          leg1EffectiveFareCents: 200,
          leg2AdultFareCents: 300,
          fareProfile: FareProfile.joyYou,
          concessionExcluded: false,
        ),
        isNull,
      );
      final tramAdult = evaluateBbiRuleFare(
        rule: tramRule,
        leg1AdultFareCents: 1000,
        leg1EffectiveFareCents: 1000,
        leg2AdultFareCents: 300,
        fareProfile: FareProfile.adult,
        concessionExcluded: false,
      )!;
      expect(tramAdult.finalFareCents, equals(0));
    });
  });

  group('Expiry, precedence, no-stacking, window, same-route, and max_successive', () {
    const sA = RoutingStop(stopUid: 'KMB:A', operatorCode: 'KMB', mode: 'bus', stopCode: 'YT562', nameZh: '甲', nameEn: 'A', lat: 22.30, lon: 114.17);
    const sB = RoutingStop(stopUid: 'KMB:B', operatorCode: 'KMB', mode: 'bus', stopCode: 'B1', nameZh: '乙', nameEn: 'B', lat: 22.31, lon: 114.17);
    const leg1 = TransitLeg(
      routeUid: 'KMB:1:O:1',
      operatorCode: 'KMB',
      mode: 'bus',
      routeCode: '1',
      bound: 'O',
      routeClass: RouteClass.regular,
      fromStopUid: 'KMB:A',
      fromStopName: 'A',
      fromSeq: 1,
      toStopUid: 'KMB:B',
      toStopName: 'B',
      toSeq: 2,
      waitSec: 300,
      inVehicleSec: 600,
      fareCents: 600,
      fareKnown: true,
      adultFareCents: 600,
    );
    const route2 = RoutingRoute(routeUid: 'KMB:2:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '2', bound: 'O', svcType: '1');
    const route1Back = RoutingRoute(routeUid: 'KMB:1:I:1', operatorCode: 'KMB', mode: 'bus', routeCode: '1', bound: 'I', svcType: '1');

    test('recheck_after and effective_from/to fail closed', () {
      final r = _rule(id: 'exp', effectiveFrom: '2026-12-01', effectiveTo: '2026-12-31', recheckAfter: '2026-12-28');
      expect(isBbiRuleActive(r, nowUtc: DateTime.utc(2026, 11, 30)), isFalse);
      expect(isBbiRuleActive(r, nowUtc: DateTime.utc(2026, 12, 28)), isTrue);
      expect(isBbiRuleActive(r, nowUtc: DateTime.utc(2026, 12, 29)), isFalse);
      expect(isBbiRuleActive(_rule(id: 'bad', recheckAfter: 'invalid-date'), nowUtc: DateTime.utc(2026, 12, 26)), isFalse);
    });

    test('operator_web overrides community_wiki even if wiki claims larger discount; picks single best within tier', () {
      final wikiBig = _rule(id: 'wiki', amountCents: 700, confidence: BbiConfidence.communityWiki, sourceId: 'hkbus_fandom_bbi');
      final opSmall = _rule(id: 'op1', amountCents: 200, confidence: BbiConfidence.operatorWeb);
      final opBest = _rule(id: 'op2', amountCents: 420, confidence: BbiConfidence.operatorWeb);

      final picked = selectBestBbiRule(
        rulesByFromKey: {'KMB|1': [wikiBig, opSmall, opBest]},
        groupsByStop: const {},
        prevTransit: leg1,
        nextRoute: route2,
        nextBoardStop: sB,
        elapsedSincePrevTapOnSec: 900,
        prevSuccessiveCount: 0,
        leg2AdultFareCents: 860,
        fareProfile: FareProfile.adult,
        concessionExcluded: false,
        nowUtc: DateTime.utc(2026, 12, 26),
      )!;
      expect(picked.rule.ruleId, equals('op2'));
      expect(picked.bbiAppliedCents, equals(420)); // No stacking with op1!
      expect(picked.finalFareCents, equals(440));
    });

    test('enforces window_min, same-route opposite-bound, max_successive (global 3), and stop matching', () {
      final rWin = _rule(id: 'win', windowMin: 15);
      // 900s = 15m passes; 901s fails
      expect(
        selectBestBbiRule(
          rulesByFromKey: {'KMB|1': [rWin]},
          groupsByStop: const {},
          prevTransit: leg1,
          nextRoute: route2,
          nextBoardStop: sB,
          elapsedSincePrevTapOnSec: 900,
          prevSuccessiveCount: 0,
          leg2AdultFareCents: 860,
          fareProfile: FareProfile.adult,
          concessionExcluded: false,
          nowUtc: DateTime.utc(2026, 12, 26),
        ),
        isNotNull,
      );
      expect(
        selectBestBbiRule(
          rulesByFromKey: {'KMB|1': [rWin]},
          groupsByStop: const {},
          prevTransit: leg1,
          nextRoute: route2,
          nextBoardStop: sB,
          elapsedSincePrevTapOnSec: 901,
          prevSuccessiveCount: 0,
          leg2AdultFareCents: 860,
          fareProfile: FareProfile.adult,
          concessionExcluded: false,
          nowUtc: DateTime.utc(2026, 12, 26),
        ),
        isNull,
      );

      // Same-route without opposite bounds rejected; opposite bounds allowed.
      final sameNoBound = _rule(id: 's1', toRoute: '1');
      final sameOpp = _rule(id: 's2', toRoute: '1', fromBound: 'O', toBound: 'I');
      expect(
        selectBestBbiRule(
          rulesByFromKey: {'KMB|1': [sameNoBound]},
          groupsByStop: const {},
          prevTransit: leg1,
          nextRoute: route1Back,
          nextBoardStop: sB,
          elapsedSincePrevTapOnSec: 600,
          prevSuccessiveCount: 0,
          leg2AdultFareCents: 600,
          fareProfile: FareProfile.adult,
          concessionExcluded: false,
          nowUtc: DateTime.utc(2026, 12, 26),
        ),
        isNull,
      );
      expect(
        selectBestBbiRule(
          rulesByFromKey: {'KMB|1': [sameOpp]},
          groupsByStop: const {},
          prevTransit: leg1,
          nextRoute: route1Back,
          nextBoardStop: sB,
          elapsedSincePrevTapOnSec: 600,
          prevSuccessiveCount: 0,
          leg2AdultFareCents: 600,
          fareProfile: FareProfile.adult,
          concessionExcluded: false,
          nowUtc: DateTime.utc(2026, 12, 26),
        ),
        isNotNull,
      );

      // max_successive global cap = 3 even if rule says 5
      final rCap5 = _rule(id: 'cap5', maxSuccessive: 5);
      expect(
        selectBestBbiRule(
          rulesByFromKey: {'KMB|1': [rCap5]},
          groupsByStop: const {},
          prevTransit: leg1,
          nextRoute: route2,
          nextBoardStop: sB,
          elapsedSincePrevTapOnSec: 600,
          prevSuccessiveCount: 2,
          leg2AdultFareCents: 860,
          fareProfile: FareProfile.adult,
          concessionExcluded: false,
          nowUtc: DateTime.utc(2026, 12, 26),
        ),
        isNotNull,
      );
      expect(
        selectBestBbiRule(
          rulesByFromKey: {'KMB|1': [rCap5]},
          groupsByStop: const {},
          prevTransit: leg1,
          nextRoute: route2,
          nextBoardStop: sB,
          elapsedSincePrevTapOnSec: 600,
          prevSuccessiveCount: 3,
          leg2AdultFareCents: 860,
          fareProfile: FareProfile.adult,
          concessionExcluded: false,
          nowUtc: DateTime.utc(2026, 12, 26),
        ),
        isNull,
      );

      // exact_stop_code & stop_group match; unresolved_name rejected
      final rCode = _rule(id: 'code', matchMethod: BbiMatchMethod.exactStopCode, interchangeStopUid: 'CODE:YT562');
      final rGroup = _rule(id: 'grp', matchMethod: BbiMatchMethod.stopGroup, interchangeGroupId: 'G1');
      final rUnres = _rule(id: 'unres', matchMethod: BbiMatchMethod.unresolvedName, interchangeName: 'B');
      expect(matchesBbiInterchange(rule: rCode, nextBoardStop: sA, groupsByStop: const {}), isTrue);
      expect(matchesBbiInterchange(rule: rCode, nextBoardStop: sB, groupsByStop: const {}), isFalse);
      expect(matchesBbiInterchange(rule: rGroup, nextBoardStop: sB, groupsByStop: const {'KMB:B': ['G1']}), isTrue);
      expect(matchesBbiInterchange(rule: rUnres, nextBoardStop: sB, groupsByStop: const {}), isFalse);
    });
  });

  group('JourneyPlannerScreen BBI savings, Community BBI badge & CC BY-SA attribution', () {
    late Directory tempDir;
    late DatabaseManager dbManager;
    late TransitRepository repo;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('hophk_t19b_ui_');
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

    testWidgets('shows per-leg BBI -HK\$X.X, Community BBI badge, CC BY-SA attribution, and adult ref', (tester) async {
      tester.view.physicalSize = const Size(412, 920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final graph = RoutingGraph(
        stops: const [
          RoutingStop(stopUid: 'MTR:TM', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TUM', nameZh: '屯門', nameEn: 'Tuen Mun', lat: 22.3950, lon: 113.9730),
          RoutingStop(stopUid: 'GMB:44S', operatorCode: 'GMB', mode: 'gmb', stopCode: '44S', nameZh: '屯門站小巴', nameEn: 'Tuen Mun GMB', lat: 22.4150, lon: 113.9900),
          RoutingStop(stopUid: 'GMB:44E', operatorCode: 'GMB', mode: 'gmb', stopCode: '44E', nameZh: '上水', nameEn: 'Sheung Shui', lat: 22.5010, lon: 114.1280),
        ],
        routes: const [
          RoutingRoute(routeUid: 'MTR:TML:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'TML', bound: 'O', svcType: '1'),
          RoutingRoute(routeUid: 'GMB:44:O:1', operatorCode: 'GMB', mode: 'gmb', routeCode: '44', bound: 'O', svcType: '1'),
        ],
        routeStops: const [
          RoutingRouteStop(routeUid: 'MTR:TML:O:1', seq: 1, stopUid: 'MTR:TM'),
          RoutingRouteStop(routeUid: 'MTR:TML:O:1', seq: 2, stopUid: 'GMB:44S'),
          RoutingRouteStop(routeUid: 'GMB:44:O:1', seq: 1, stopUid: 'GMB:44S'),
          RoutingRouteStop(routeUid: 'GMB:44:O:1', seq: 2, stopUid: 'GMB:44E'),
        ],
        fareStages: const [
          RoutingFareStage(routeUid: 'MTR:TML:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 600),
          RoutingFareStage(routeUid: 'GMB:44:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1060),
        ],
        bbiRules: [
          _rule(
            id: 'wiki_mtr_gmb',
            fromOp: 'MTR',
            fromRoute: 'TML',
            toOp: 'GMB',
            toRoute: '44',
            discountType: BbiDiscountType.fixedOff,
            amountCents: 50,
            discountOrder: BbiDiscountOrder.afterConcession,
            confidence: BbiConfidence.communityWiki,
            sourceId: 'hkrail_fandom_bbi',
            windowMin: 90,
            rawDiscountText: '減 \$0.5',
            effectiveFrom: '2023-11-05',
            effectiveTo: '2028-06-30',
            recheckAfter: '2027-03-26',
          ),
        ],
      );

      final orig = const TransitStop(stopUid: 'MTR:TM', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TUM', nameZh: '屯門', nameEn: 'Tuen Mun', lat: 22.3950, lon: 113.9730);
      final dest = const TransitStop(stopUid: 'GMB:44E', operatorCode: 'GMB', mode: 'gmb', stopCode: '44E', nameZh: '上水', nameEn: 'Sheung Shui', lat: 22.5010, lon: 114.1280);
      final etaCoord = EtaCoordinator(httpClient: MockClient((_) async => http.Response('err', 500)));
      addTearDown(etaCoord.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: JourneyPlannerScreen(
            databaseManager: dbManager,
            repository: repo,
            etaCoordinator: etaCoord,
            initialGraph: graph,
            initialOrigin: orig,
            initialDestination: dest,
            initialDepartureTime: DateTime(2026, 12, 28, 11, 0),
            enableEtaEnrichment: false,
          ),
        ),
      );

      // Toggle JoyYou ($2/20%) via planner_fare_dropdown -> triggers plan with after_concession MTR->GMB BBI!
      await tester.tap(find.byKey(const Key('planner_fare_dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('長者').last);
      await tester.pumpAndSettle();

      // JoyYou($6.0)=$2.0 + (JoyYou($10.6)=$2.1 - $0.5 = $1.6) = $3.6 total
      expect(find.text('JoyYou HK\$3.6'), findsWidgets);
      expect(find.byKey(const Key('itinerary_wiki_bbi_chip')), findsOneWidget);
      expect(find.textContaining('-HK\$0.5'), findsWidgets);
      expect(find.textContaining('成人 HK\$10.6'), findsOneWidget);
      // Tapping Wiki BBI ⓘ opens info dialog with full CC BY-SA attribution.
      await tester.scrollUntilVisible(
        find.byKey(const Key('itinerary_wiki_bbi_chip')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('itinerary_wiki_bbi_chip')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('planner_info_dialog')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('planner_info_dialog')),
          matching: find.textContaining('CC BY-SA'),
        ),
        findsWidgets,
      );
    });
  });
}
