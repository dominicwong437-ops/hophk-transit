import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/route_search_utils.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/map/pedestrian_pathfinder.dart';
import 'package:hophk_transit/routing/bbi_engine.dart';
import 'package:hophk_transit/routing/live_eta_filter.dart';
import 'package:hophk_transit/routing/routing_graph.dart';
import 'package:hophk_transit/routing/routing_models.dart';
import 'package:hophk_transit/routing/schedule_and_fare.dart';
import 'package:hophk_transit/routing/venue_entrance_loader.dart';
import 'package:hophk_transit/routing/walk_estimator.dart';
import 'package:hophk_transit/routing/walk_model.dart';
import 'package:hophk_transit/service/service_calendar.dart';
import 'package:hophk_transit/service/service_status_resolver.dart';
import 'package:hophk_transit/ui/itinerary_presenter.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/route_timetable_view.dart';
import 'package:latlong2/latlong.dart';

Uint8List _buildSyntheticHpedV2({
  required List<(double lat, double lon, int elevDm)> nodes,
  required List<(int u, int v, int lenM, int flags)> edges,
}) {
  final total = 16 + nodes.length * 10 + edges.length * 11;
  final data = ByteData(total);
  data.setUint8(0, 0x48); // H
  data.setUint8(1, 0x50); // P
  data.setUint8(2, 0x45); // E
  data.setUint8(3, 0x44); // D
  data.setUint16(4, 2, Endian.little); // v2
  data.setUint16(6, 0, Endian.little);
  data.setUint32(8, nodes.length, Endian.little);
  data.setUint32(12, edges.length, Endian.little);
  var pos = 16;
  for (final n in nodes) {
    data.setInt32(pos, (n.$1 * 1e6).round(), Endian.little);
    data.setInt32(pos + 4, (n.$2 * 1e6).round(), Endian.little);
    data.setInt16(pos + 8, n.$3, Endian.little);
    pos += 10;
  }
  for (final e in edges) {
    data.setUint32(pos, e.$1, Endian.little);
    data.setUint32(pos + 4, e.$2, Endian.little);
    data.setUint16(pos + 8, e.$3, Endian.little);
    data.setUint8(pos + 10, e.$4);
    pos += 11;
  }
  return data.buffer.asUint8List();
}

void main() {
  group('Batch 2 regressions', () {
    test('#1 collapseDisplayFrequencyBands merges oscillating short bands into range', () {
      const bands = [
        FrequencyInfo(serviceId: 'WK', startTime: '06:00:00', endTime: '06:22:00', headwaySec: 420),
        FrequencyInfo(serviceId: 'WK', startTime: '06:22:00', endTime: '06:37:00', headwaySec: 900),
        FrequencyInfo(serviceId: 'WK', startTime: '06:37:00', endTime: '06:52:00', headwaySec: 420),
        FrequencyInfo(serviceId: 'WK', startTime: '06:52:00', endTime: '07:07:00', headwaySec: 900),
        FrequencyInfo(serviceId: 'WK', startTime: '07:07:00', endTime: '09:00:00', headwaySec: 600),
      ];
      final collapsed = collapseDisplayFrequencyBands(bands);
      expect(collapsed.length, lessThan(bands.length));
      expect(collapsed.first.startTime, '06:00:00');
      expect(collapsed.first.minHeadwaySec, 420);
      expect(collapsed.first.maxHeadwaySec, 900);
      expect(collapsed.first.maxHeadwaySec, greaterThan(collapsed.first.minHeadwaySec));
    });

    testWidgets('#4 RouteTimetableView renders fixed-clock ferry departures grid', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RouteTimetableView(
              frequencies: const [],
              firstLast: const [
                FirstLastInfo(dayType: 'WEEKDAY', firstTime: '07:00:00', lastTime: '22:00:00'),
              ],
              departures: const [
                RouteDepartureInfo(dayType: 'WEEKDAY', depTime: '07:00'),
                RouteDepartureInfo(dayType: 'WEEKDAY', depTime: '07:30'),
                RouteDepartureInfo(dayType: 'WEEKDAY', depTime: '08:15'),
              ],
              referenceTime: DateTime(2027, 1, 4, 7, 10), // Monday
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('route_timetable_departures_WEEKDAY')), findsOneWidget);
      expect(find.text('07:00'), findsOneWidget);
      expect(find.text('07:30'), findsOneWidget);
      expect(find.text('08:15'), findsOneWidget);
    });

    test('#ETA-Hide & #20 strictly hides uncatchable ETAs and removes fabricated 1-min same-stop transfer', () {
      final departUtc = DateTime.utc(2027, 1, 4, 1, 0); // 09:00 HKT
      const walkAccess = WalkLeg(
        fromId: 'orig',
        toId: 'KMB:S1',
        fromLabel: '起點',
        toLabel: 'KMB:S1',
        distanceMeters: 360,
        durationSec: 300, // 5 min walk
        distanceSource: WalkDistanceSource.verified,
        isTransfer: false,
      );
      const leg1 = TransitLeg(
        routeUid: 'KMB:49X:O:1',
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: '49X',
        bound: 'O',
        fromStopUid: 'KMB:S1',
        fromStopName: '城門隧道口',
        toStopUid: 'KMB:S2',
        toStopName: '轉車站',
        fromSeq: 1,
        toSeq: 5,
        waitSec: 360,
        inVehicleSec: 600, // 10 min ride
        headwaySec: 720,
        fareCents: 910,
        adultFareCents: 910,
        fareKnown: true,
        fareSource: 'fare_stage:one_way:ALL',
        routeClass: RouteClass.regular,
        isSuspended: false,
      );
      // Same-stop transfer with NO explicit walk leg between leg1 and leg2.
      const leg2 = TransitLeg(
        routeUid: 'KMB:40:O:1',
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: '40',
        bound: 'O',
        fromStopUid: 'KMB:S2',
        fromStopName: '轉車站',
        toStopUid: 'KMB:S3',
        toStopName: '終點站',
        fromSeq: 1,
        toSeq: 6,
        waitSec: 420,
        inVehicleSec: 720,
        headwaySec: 900,
        fareCents: 710,
        adultFareCents: 710,
        fareKnown: true,
        fareSource: 'fare_stage:one_way:ALL',
        routeClass: RouteClass.regular,
        isSuspended: false,
      );
      const itinerary = JourneyItinerary(
        legs: [walkAccess, leg1, leg2],
        totalTimeSec: 2400,
        totalWalkSec: 300,
        totalWalkMeters: 360,
        transfers: 1,
        totalFareCents: 1620,
        fareStatus: FareStatus.known,
        timeLabel: TimeLabel.estimated,
        generalizedCostSec: 2400,
        signature: 'KMB:49X:O:1|KMB:40:O:1',
      );

      // Leg 1 earliestBoard = 09:00 + 5m walk + 30s buffer = 09:05:30 HKT.
      // 09:03 (uncatchable) must be hidden; 09:08 (catchable) kept.
      // Leg 1 arrives S2 at 09:08 + 10m = 09:18 HKT.
      // Leg 2 earliestBoard = 09:18 + 60s transfer+boarding buffer = 09:19 HKT.
      // 09:17 & 09:18:30 are uncatchable -> all Leg 2 ETAs hidden -> fallback to headway.
      final legEtas = <String, EtaResult>{
        'KMB:49X:O:1|KMB:S1': EtaResult(
          operatorCode: 'KMB',
          status: EtaStatus.live,
          fetchedAt: departUtc,
          entries: [
            EtaEntry(etaTime: departUtc.add(const Duration(minutes: 3)), minutes: 3),
            EtaEntry(etaTime: departUtc.add(const Duration(minutes: 8)), minutes: 8),
          ],
        ),
        'KMB:40:O:1|KMB:S2': EtaResult(
          operatorCode: 'KMB',
          status: EtaStatus.live,
          fetchedAt: departUtc,
          entries: [
            EtaEntry(etaTime: departUtc.add(const Duration(minutes: 17)), minutes: 17),
            EtaEntry(
              etaTime: departUtc.add(const Duration(minutes: 18, seconds: 30)),
              minutes: 18,
            ),
          ],
        ),
      };

      final evals = evaluateItineraryEtas(
        itinerary: itinerary,
        legEtas: legEtas,
        etaKeyFor: (l) => '${l.routeUid}|${l.fromStopUid}',
        departureTime: departUtc,
        isPublicHoliday: false,
        isDepartNow: true,
      );

      final e1 = evals['KMB:49X:O:1|KMB:S1']!;
      expect(e1.usingLiveEta, isTrue);
      expect(e1.catchableEntries.length, 1);
      expect(e1.catchableEntries.first.etaTime, departUtc.add(const Duration(minutes: 8)));
      expect(e1.filteredOutCount, 1);

      final e2 = evals['KMB:40:O:1|KMB:S2']!;
      expect(e2.usingLiveEta, isFalse);
      expect(e2.fellBackToStatic, isTrue);
      expect(e2.catchableEntries, isEmpty);

      // Present itinerary and verify:
      // 1) Leg 1 shows only the catchable 09:08 ETA (never 3 分).
      // 2) Synthetic zero-second same-stop transfer row has empty durationLabel (no fabricated '1 分').
      // 3) Leg 2 falls back cleanly to headway label '每 15 分鐘一班'.
      final snapshots = <String, LegEtaSnapshot>{
        for (final entry in evals.entries)
          entry.key: LegEtaSnapshot(
            etaTimes: entry.value.catchableEntries
                .map((e) => e.etaTime)
                .whereType<DateTime>()
                .toList(),
            isLive: entry.value.usingLiveEta,
            checked: true,
            earliestBoardTime: entry.value.earliestBoardTimeUtc,
            estBoardTime: entry.value.estBoardTimeUtc,
            estArrivalTime: entry.value.estArrivalTimeUtc,
            isTight: entry.value.isTight,
          ),
      };
      final vm = const ItineraryPresenter().present(
        itinerary,
        PresentationContext(
          departTime: departUtc,
          now: departUtc,
          stopNameZh: (uid, fb) => uid,
          legEtas: snapshots,
        ),
      );

      final transitRows = vm.legs.where((r) => !r.isWalk).toList();
      expect(transitRows.length, 2);
      expect(transitRows[0].departureSource, DepartureSource.live);
      expect(transitRows[0].departureLabel, isNot(contains('3 分')));
      expect(transitRows[1].departureLabel, contains('每 15 分鐘一班'));

      // Same-stop transfer row sits between transit leg 0 and transit leg 1.
      final syntheticTransfer = vm.legs.firstWhere(
        (r) => r.isWalk && r.fromStopName == 'KMB:S2' && r.toStopName == 'KMB:S2',
      );
      expect(syntheticTransfer.durationLabel, isEmpty);
    });

    test('#12/#15 HPED v2 3D elevation climb penalty & unreachable hillside guard', () {
      // Component A: steep uphill 0 -> 1 (+60m over 200m).
      // Component B: disconnected island 2 -> 3.
      final raw = _buildSyntheticHpedV2(
        nodes: [
          (22.4200, 114.2000, 100), // 10.0m
          (22.4218, 114.2000, 700), // 70.0m (+60m climb)
          (22.4230, 114.2000, 750), // disconnected node across hillside ravine
          (22.4235, 114.2000, 760),
        ],
        edges: [
          (0, 1, 200, 0),
          (2, 3, 55, 0),
        ],
      );
      final pf = PedestrianPathfinder.fromRawBytes(raw);
      expect(pf.version, 2);
      expect(pf.hasElevations, isTrue);

      final uphill = pf.findPath(
        const LatLng(22.4200, 114.2000),
        const LatLng(22.4218, 114.2000),
      );
      expect(uphill.isActualFootpath, isTrue);
      expect(uphill.hasElevationProfile, isTrue);
      expect(uphill.cumulativeClimbMeters, closeTo(60.0, 0.5));
      expect(elevationClimbDiscomfortPenaltySec(60.0), greaterThan(200));

      // Disconnected hillside endpoints that both snap to graph must report isUnreachable.
      final estimator = PedGraphWalkEstimator(pathfinder: pf);
      final blocked = estimator.estimate(
        const LatLng(22.4200, 114.2000),
        const LatLng(22.4230, 114.2000),
        const WalkContext(
          config: RoutingConfig(),
          fromId: 'hill_a',
          toId: 'cuhk_b',
        ),
      );
      expect(blocked.isUnreachable, isTrue);
    });

    test('#17 ServiceStatusResolver corroborates live ETA with green dot when schedule missing', () {
      final status = ServiceStatusResolver.resolve(
        routeUid: 'MTR:EAL:O:1',
        mode: 'mtr',
        referenceTime: DateTime(2027, 1, 4, 14, 0),
        firstLastRows: const [],
        frequencies: const [],
        hasActiveLiveEta: true,
      );
      expect(status.tone, ServiceStatusTone.normal);
      expect(status.phase, ServicePhase.running);
      expect(status.evidence, ServiceStatusEvidence.etaOnly);
    });

    test('#18 matchVenueAnchor expands multi-entrance OSM venue (CUHK)', () {
      const cuhk = VenueRecord(
        venueKey: 'cuhk',
        nameZh: '香港中文大學',
        nameEn: 'The Chinese University of Hong Kong',
        category: 'university',
        entrances: [
          EntrancePoint(id: 'cuhk_main', lat: 22.4165, lon: 114.2097, labelZh: '正門'),
          EntrancePoint(id: 'cuhk_uni_stn', lat: 22.4133, lon: 114.2102, labelZh: '大學站'),
          EntrancePoint(id: 'cuhk_chung_chi', lat: 22.4158, lon: 114.2089, labelZh: '崇基門'),
        ],
      );
      final anchor = matchVenueAnchor(
        role: 'dest',
        placeId: 'place_cuhk',
        nameZh: '香港中文大學',
        nameEn: 'Chinese University of Hong Kong',
        lat: 22.4196,
        lon: 114.2068,
        venues: const [cuhk],
      );
      expect(anchor, isNotNull);
      expect(anchor!.isCentroidFallback, isFalse);
      expect(anchor.entrances.length, 3);
      expect(anchor.entrances.any((e) => e.id.endsWith(':cuhk_uni_stn')), isTrue);
    });

    test('#19 BBI matches same stop_group bay fallback and wildcard route rule', () {
      final nowUtc = DateTime.utc(2027, 1, 4, 2, 0);
      const rule = BbiRule(
        ruleId: 'kmb_smt_wild',
        fromOp: 'KMB',
        fromRoute: '49X',
        toOp: 'KMB',
        toRoute: '*',
        interchangeStopUid: 'KMB:BAY_A',
        matchMethod: BbiMatchMethod.exactStopCode,
        windowMin: 150,
        discountType: BbiDiscountType.fixedOff,
        amountCents: 420,
        discountOrder: BbiDiscountOrder.beforeConcession,
        sourceId: 'kmb_bbi',
        confidence: BbiConfidence.operatorWeb,
        rawDiscountText: '-\$4.2',
        fetchedAt: '2027-01-01T00:00:00Z',
        recheckAfter: '2027-12-31',
      );
      const prevLeg = TransitLeg(
        routeUid: 'KMB:49X:O:1',
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: '49X',
        bound: 'O',
        fromStopUid: 'KMB:ORIG',
        fromStopName: '青衣',
        toStopUid: 'KMB:BAY_B',
        toStopName: '城門隧道轉車站',
        fromSeq: 1,
        toSeq: 8,
        waitSec: 180,
        inVehicleSec: 600,
        fareCents: 910,
        adultFareCents: 910,
        fareKnown: true,
        fareSource: 'fare_stage',
        routeClass: RouteClass.regular,
        isSuspended: false,
      );
      const nextRoute = RoutingRoute(
        routeUid: 'KMB:40X:O:1',
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: '40X',
        bound: 'O',
        svcType: '1',
        origZh: '烏溪沙',
        origEn: 'WU KAI SHA',
        destZh: '葵涌邨',
        destEn: 'KWAI CHUNG',
      );
      const nextBoardStop = RoutingStop(
        stopUid: 'KMB:BAY_B',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'BAY_B',
        nameZh: '城門隧道轉車站',
        nameEn: 'SHING MUN TUNNEL',
        lat: 22.381,
        lon: 114.138,
      );
      final eval = selectBestBbiRule(
        rulesByFromKey: const {'KMB|49X': [rule]},
        groupsByStop: const {
          'KMB:BAY_A': ['GRP:SMT'],
          'KMB:BAY_B': ['GRP:SMT'],
        },
        prevTransit: prevLeg,
        nextRoute: nextRoute,
        nextBoardStop: nextBoardStop,
        prevAlightStop: nextBoardStop,
        elapsedSincePrevTapOnSec: 900,
        prevSuccessiveCount: 0,
        leg2AdultFareCents: 910,
        fareProfile: FareProfile.adult,
        concessionExcluded: false,
        nowUtc: nowUtc,
      );
      expect(eval, isNotNull);
      expect(eval!.bbiAppliedCents, 420);
      expect(eval.finalFareCents, 490);
    });

    test('#21 GMB region prefix stripped and GPS proximity ranks within prefix tier', () {
      expect(stripGmbRegionPrefixCode('GMB', 'NT-27'), '27');
      expect(stripGmbRegionPrefixCode('GMB', 'HKI-1'), '1');
      expect(stripGmbRegionPrefixCode('KMB', '27'), '27');

      const farRoute = TransitRoute(
        routeUid: 'GMB:HKI-27:O:1',
        operatorCode: 'GMB',
        mode: 'gmb',
        routeCode: 'HKI-27',
        bound: 'O',
        svcType: '1',
        origZh: '鴨脷洲',
        origEn: 'AP LEI CHAU',
        destZh: '香港仔',
        destEn: 'ABERDEEN',
        isJointOp: false,
      );
      const nearRoute = TransitRoute(
        routeUid: 'GMB:NT-27:O:1',
        operatorCode: 'GMB',
        mode: 'gmb',
        routeCode: 'NT-27',
        bound: 'O',
        svcType: '1',
        origZh: '沙田',
        origEn: 'SHA TIN',
        destZh: '香港科學園',
        destEn: 'SCIENCE PARK',
        isJointOp: false,
      );
      final entries = buildRouteSearchEntries(
        routes: const [farRoute, nearRoute],
        query: '27',
        distancesByRouteUid: const {
          'GMB:HKI-27:O:1': 18500.0,
          'GMB:NT-27:O:1': 120.0,
        },
        gpsEnabled: true,
      );
      expect(entries.length, 2);
      expect(entries.first.primary.routeUid, 'GMB:NT-27:O:1');
    });
  });
}
