// T14 unit tests for generalized ranking score (honest displayed time),
// peak-hour road congestion (road only, weekday non-holiday), GMB/bus full-risk badges,
// low-freq transfer miss-risk, last-service >=5m safety margin, short-walk <=800m dominance,
// and direction-aware auto-expiring DisruptionOverlay (MTR 15m / road 90m TTL).

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/routing.dart';

VenueAnchor _pt(String id, String name, double lat, double lon) =>
    VenueAnchor.centroid(id: id, nameEn: name, lat: lat, lon: lon);

void main() {
  test('Generalized score keeps display totalTimeSec honest; short walk <=800m demotes tiny-savings ride unless badWeather', () {
    // Direct walk ~400m straight (~520m urban, ~434s walk).
    // Short bus saves < 4m -> demoted to fallbackItineraries on dry day, kept when badWeather=true.
    final graph = RoutingGraph(
      stops: const [
        RoutingStop(stopUid: 'KMB:W1', operatorCode: 'KMB', mode: 'bus', stopCode: 'W1', nameZh: '甲', nameEn: 'Stop W1', lat: 22.3000, lon: 114.1700),
        RoutingStop(stopUid: 'KMB:W2', operatorCode: 'KMB', mode: 'bus', stopCode: 'W2', nameZh: '乙', nameEn: 'Stop W2', lat: 22.3036, lon: 114.1700),
      ],
      routes: const [
        RoutingRoute(routeUid: 'KMB:SW:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: 'SW', bound: 'O', svcType: '1'),
      ],
      routeStops: const [
        RoutingRouteStop(routeUid: 'KMB:SW:O:1', seq: 1, stopUid: 'KMB:W1'),
        RoutingRouteStop(routeUid: 'KMB:SW:O:1', seq: 2, stopUid: 'KMB:W2'),
      ],
      fareStages: const [
        RoutingFareStage(routeUid: 'KMB:SW:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 500),
      ],
      frequencies: const [
        RoutingFrequency(routeUid: 'KMB:SW:O:1', serviceId: 'ALL', startTime: '06:00:00', endTime: '23:00:00', headwaySec: 600),
      ],
    );

    final dt = DateTime(2026, 12, 28, 14, 0);
    final dryRes = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('o', 'W1', 22.3000, 114.1700),
        destination: _pt('d', 'W2', 22.3036, 114.1700),
        departureTime: dt,
        config: const RoutingConfig(badWeather: false),
      ),
    );
    expect(dryRes.itineraries.single.transitLegs, isEmpty); // Walk wins!
    expect(dryRes.fallbackItineraries.any((it) => it.isShortWalkDominated), isTrue);
    final busFallback = dryRes.fallbackItineraries.firstWhere((it) => it.isShortWalkDominated);
    // Display totalTimeSec is NOT inflated with boarding inconvenience (210s)!
    expect(busFallback.rankingScoreSec - busFallback.totalTimeSec, greaterThanOrEqualTo(210));

    final wetRes = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('o', 'W1', 22.3000, 114.1700),
        destination: _pt('d', 'W2', 22.3036, 114.1700),
        departureTime: dt,
        config: const RoutingConfig(badWeather: true),
      ),
    );
    // In bad weather, short-walk dominance does NOT hide transit.
    expect(wetRes.itineraries.any((it) => it.transitLegs.isNotEmpty), isTrue);
  });

  test('Same-system transfer (+3m) scores cheaper than cross-mode transfer (+5m)', () {
    final graph = RoutingGraph(
      stops: const [
        RoutingStop(stopUid: 'KMB:A', operatorCode: 'KMB', mode: 'bus', stopCode: 'A', nameZh: '甲', nameEn: 'A', lat: 22.3000, lon: 114.1700),
        RoutingStop(stopUid: 'KMB:B', operatorCode: 'KMB', mode: 'bus', stopCode: 'B', nameZh: '乙', nameEn: 'B', lat: 22.3100, lon: 114.1700),
        RoutingStop(stopUid: 'KMB:C', operatorCode: 'KMB', mode: 'bus', stopCode: 'C', nameZh: '丙', nameEn: 'C', lat: 22.3200, lon: 114.1700),
      ],
      routes: const [
        RoutingRoute(routeUid: 'KMB:1:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '1', bound: 'O', svcType: '1'),
        RoutingRoute(routeUid: 'KMB:2:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '2', bound: 'O', svcType: '1', avgSpeedMpsOverride: 5.8),
        RoutingRoute(routeUid: 'GMB:3:O:1', operatorCode: 'GMB', mode: 'gmb', routeCode: '3', bound: 'O', svcType: '1', avgSpeedMpsOverride: 5.8),
      ],
      routeStops: const [
        RoutingRouteStop(routeUid: 'KMB:1:O:1', seq: 1, stopUid: 'KMB:A'),
        RoutingRouteStop(routeUid: 'KMB:1:O:1', seq: 2, stopUid: 'KMB:B'),
        RoutingRouteStop(routeUid: 'KMB:2:O:1', seq: 1, stopUid: 'KMB:B'),
        RoutingRouteStop(routeUid: 'KMB:2:O:1', seq: 2, stopUid: 'KMB:C'),
        RoutingRouteStop(routeUid: 'GMB:3:O:1', seq: 1, stopUid: 'KMB:B'),
        RoutingRouteStop(routeUid: 'GMB:3:O:1', seq: 2, stopUid: 'KMB:C'),
      ],
      fareStages: const [
        RoutingFareStage(routeUid: 'KMB:1:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 600),
        RoutingFareStage(routeUid: 'KMB:2:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 600),
        RoutingFareStage(routeUid: 'GMB:3:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 600),
      ],
      frequencies: const [
        RoutingFrequency(routeUid: 'KMB:1:O:1', serviceId: 'ALL', startTime: '06:00:00', endTime: '23:00:00', headwaySec: 600),
        RoutingFrequency(routeUid: 'KMB:2:O:1', serviceId: 'ALL', startTime: '06:00:00', endTime: '23:00:00', headwaySec: 600),
        RoutingFrequency(routeUid: 'GMB:3:O:1', serviceId: 'ALL', startTime: '06:00:00', endTime: '23:00:00', headwaySec: 600),
      ],
    );
    final res = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('o', 'A', 22.3000, 114.1700),
        destination: _pt('d', 'C', 22.3200, 114.1700),
        departureTime: DateTime(2026, 12, 28, 14, 0),
      ),
    );
    final sameSys = res.itineraries.firstWhere((it) => it.transitLegs.last.routeCode == '2');
    final crossMode = res.itineraries.firstWhere((it) => it.transitLegs.last.routeCode == '3');
    // Same wall-clock time; tiered transfer penalty is 330s (same-stop same-mode)
    // vs 570s (cross-mode: 480 + 90 buffer), so cross-mode pays +240s more.
    expect(sameSys.totalTimeSec, equals(crossMode.totalTimeSec));
    expect(crossMode.rankingScoreSec - sameSys.rankingScoreSec, equals(240));
    expect(res.itineraries.first.transitLegs.last.routeCode, '2');
  });

  test('Peak road congestion affects road modes only on weekday non-holiday peak; GMB/bus full risk, low-freq xfer, last-service margin', () {
    // CHT corridor ~ (22.301, 114.181).
    final graph = RoutingGraph(
      stops: const [
        RoutingStop(stopUid: 'KMB:P0', operatorCode: 'KMB', mode: 'bus', stopCode: 'P0', nameZh: '總站', nameEn: 'Terminus', lat: 22.3080, lon: 114.1810),
        RoutingStop(stopUid: 'KMB:P1', operatorCode: 'KMB', mode: 'bus', stopCode: 'P1', nameZh: '紅磡', nameEn: 'Hung Hom CHT', lat: 22.3015, lon: 114.1810),
        RoutingStop(stopUid: 'KMB:P2', operatorCode: 'KMB', mode: 'bus', stopCode: 'P2', nameZh: '銅鑼灣', nameEn: 'CWB', lat: 22.2810, lon: 114.1830),
        RoutingStop(stopUid: 'MTR:M1', operatorCode: 'MTR', mode: 'mtr', stopCode: 'HUH', nameZh: '紅磡站', nameEn: 'Hung Hom MTR', lat: 22.3016, lon: 114.1811),
        RoutingStop(stopUid: 'MTR:M2', operatorCode: 'MTR', mode: 'mtr', stopCode: 'CAB', nameZh: '銅鑼灣站', nameEn: 'CWB MTR', lat: 22.2811, lon: 114.1831),
        RoutingStop(stopUid: 'GMB:G0', operatorCode: 'GMB', mode: 'gmb', stopCode: 'G0', nameZh: '起', nameEn: 'GMB Start', lat: 22.3081, lon: 114.1811),
        RoutingStop(stopUid: 'GMB:G1', operatorCode: 'GMB', mode: 'gmb', stopCode: 'G1', nameZh: '中途', nameEn: 'GMB Mid', lat: 22.3017, lon: 114.1812),
        RoutingStop(stopUid: 'GMB:G2', operatorCode: 'GMB', mode: 'gmb', stopCode: 'G2', nameZh: '終', nameEn: 'GMB End', lat: 22.2812, lon: 114.1832),
      ],
      routes: const [
        RoutingRoute(routeUid: 'KMB:102:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '102', bound: 'O', svcType: '1', isJointOp: true),
        RoutingRoute(routeUid: 'MTR:EAL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'EAL', bound: 'O', svcType: '1'),
        RoutingRoute(routeUid: 'GMB:49S:O:1', operatorCode: 'GMB', mode: 'gmb', routeCode: '49S', bound: 'O', svcType: '1'),
      ],
      routeStops: const [
        RoutingRouteStop(routeUid: 'KMB:102:O:1', seq: 1, stopUid: 'KMB:P0'),
        RoutingRouteStop(routeUid: 'KMB:102:O:1', seq: 2, stopUid: 'KMB:P1'),
        RoutingRouteStop(routeUid: 'KMB:102:O:1', seq: 3, stopUid: 'KMB:P2'),
        RoutingRouteStop(routeUid: 'MTR:EAL:O:1', seq: 1, stopUid: 'MTR:M1'),
        RoutingRouteStop(routeUid: 'MTR:EAL:O:1', seq: 2, stopUid: 'MTR:M2'),
        RoutingRouteStop(routeUid: 'GMB:49S:O:1', seq: 1, stopUid: 'GMB:G0'),
        RoutingRouteStop(routeUid: 'GMB:49S:O:1', seq: 2, stopUid: 'GMB:G1'),
        RoutingRouteStop(routeUid: 'GMB:49S:O:1', seq: 3, stopUid: 'GMB:G2'),
      ],
      fareStages: const [
        RoutingFareStage(routeUid: 'KMB:102:O:1', fromSeq: 1, toSeq: 3, dayType: 'ALL', fareFullCents: 950),
        RoutingFareStage(routeUid: 'MTR:EAL:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1200),
        RoutingFareStage(routeUid: 'GMB:49S:O:1', fromSeq: 1, toSeq: 3, dayType: 'ALL', fareFullCents: 1050),
      ],
      firstLast: const [
        RoutingFirstLast(routeUid: 'KMB:102:O:1', dayType: 'ALL', firstTime: '05:30:00', lastTime: '08:18:00'),
      ],
    );

    final peakMon = DateTime(2026, 12, 28, 8, 15);
    final resPeak = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('o', 'HH', 22.3016, 114.1811),
        destination: _pt('d', 'CWB', 22.2811, 114.1831),
        departureTime: peakMon,
      ),
    );
    final mtrIt = resPeak.itineraries.firstWhere((it) => it.transitLegs.single.operatorCode == 'MTR');
    final busIt = resPeak.itineraries.firstWhere((it) => it.transitLegs.single.operatorCode == 'KMB');
    final gmbIt = resPeak.itineraries.firstWhere((it) => it.transitLegs.single.operatorCode == 'GMB');

    // Rail unaffected by road congestion!
    expect(mtrIt.transitLegs.single.peakCongestionSec, 0);
    expect(mtrIt.cautionBadges, isEmpty);
    // Bus at seq 2 during weekday AM peak gets CHT congestion + Peak mid-route + Near last service (<5m).
    expect(busIt.transitLegs.single.peakCongestionSec, 300);
    expect(busIt.cautionBadges.any((b) => b.contains('Peak traffic est.')), isTrue);
    expect(busIt.cautionBadges.contains('Peak mid-route'), isTrue);
    expect(busIt.cautionBadges.contains('Near last service'), isTrue);
    // 19-seat GMB at seq 2 gets Full risk (GMB) badge + CHT peak congestion.
    expect(gmbIt.cautionBadges.contains('Full risk (GMB)'), isTrue);

    // Public holiday disables peak road congestion completely!
    final resHol = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('o', 'HH', 22.3016, 114.1811),
        destination: _pt('d', 'CWB', 22.2811, 114.1831),
        departureTime: peakMon,
        isPublicHoliday: true,
      ),
    );
    final busHol = resHol.itineraries.firstWhere((it) => it.transitLegs.single.operatorCode == 'KMB');
    expect(busHol.transitLegs.single.peakCongestionSec, 0);
    expect(busHol.cautionBadges.any((b) => b.contains('Peak traffic est.')), isFalse);
  });

  test('DisruptionOverlay: direction-aware suspension, delay penalty, and strict auto-expiry TTL (MTR 15m / road 90m)', () {
    final graph = RoutingGraph(
      stops: const [
        RoutingStop(stopUid: 'MTR:D1', operatorCode: 'MTR', mode: 'mtr', stopCode: 'D1', nameZh: '甲', nameEn: 'D1', lat: 22.3000, lon: 114.1700),
        RoutingStop(stopUid: 'MTR:D2', operatorCode: 'MTR', mode: 'mtr', stopCode: 'D2', nameZh: '乙', nameEn: 'D2', lat: 22.3200, lon: 114.1700),
        RoutingStop(stopUid: 'KMB:D1', operatorCode: 'KMB', mode: 'bus', stopCode: 'D1', nameZh: '甲', nameEn: 'D1 Bus', lat: 22.3001, lon: 114.1701),
        RoutingStop(stopUid: 'KMB:D2', operatorCode: 'KMB', mode: 'bus', stopCode: 'D2', nameZh: '乙', nameEn: 'D2 Bus', lat: 22.3201, lon: 114.1701),
      ],
      routes: const [
        RoutingRoute(routeUid: 'MTR:TWL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'TWL', bound: 'O', svcType: '1'),
        RoutingRoute(routeUid: 'MTR:TWL:I:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'TWL', bound: 'I', svcType: '1'),
        RoutingRoute(routeUid: 'KMB:2:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '2', bound: 'O', svcType: '1'),
      ],
      routeStops: const [
        RoutingRouteStop(routeUid: 'MTR:TWL:O:1', seq: 1, stopUid: 'MTR:D1'),
        RoutingRouteStop(routeUid: 'MTR:TWL:O:1', seq: 2, stopUid: 'MTR:D2'),
        RoutingRouteStop(routeUid: 'MTR:TWL:I:1', seq: 1, stopUid: 'MTR:D2'),
        RoutingRouteStop(routeUid: 'MTR:TWL:I:1', seq: 2, stopUid: 'MTR:D1'),
        RoutingRouteStop(routeUid: 'KMB:2:O:1', seq: 1, stopUid: 'KMB:D1'),
        RoutingRouteStop(routeUid: 'KMB:2:O:1', seq: 2, stopUid: 'KMB:D2'),
      ],
      fareStages: const [
        RoutingFareStage(routeUid: 'MTR:TWL:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 600),
        RoutingFareStage(routeUid: 'MTR:TWL:I:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 600),
        RoutingFareStage(routeUid: 'KMB:2:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 500),
      ],
    );

    final observed = DateTime.utc(2026, 12, 28, 6, 0); // 14:00 HKT
    final overlay = DisruptionOverlay(
      notices: [
        DisruptionNotice.mtrStatus(
          id: 'm1',
          severity: DisruptionSeverity.suspended,
          message: 'TWL northbound signal fault',
          observedAt: observed,
          routeCode: 'TWL',
          bound: 'O',
        ),
        DisruptionNotice.roadIncident(
          id: 'r1',
          message: 'Nathan Rd accident (slow)',
          observedAt: observed,
          routeCode: '2',
          delayPenaltySec: 420,
        ),
      ],
    );

    // 1. Active (t + 10m): TWL outbound suspended (excluded from primary, isolated in fallback w/ warning).
    //    KMB:2 gets +420s delay penalty + warning badge (NOT hard-banned).
    final activeRes = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('o', 'D1', 22.3000, 114.1700),
        destination: _pt('d', 'D2', 22.3200, 114.1700),
        departureTime: DateTime(2026, 12, 28, 14, 0),
        disruptionOverlay: overlay,
        disruptionNow: observed.add(const Duration(minutes: 10)),
      ),
    );
    expect(activeRes.itineraries.every((it) => it.transitLegs.every((l) => l.routeCode != 'TWL')), isTrue);
    expect(activeRes.fallbackItineraries.any((it) => it.isDisruptionDemoted && it.disruptionWarnings.any((w) => w.contains('Service Suspended'))), isTrue);
    final busActive = activeRes.itineraries.single;
    expect(busActive.disruptionWarnings, contains('Nathan Rd accident (slow)'));

    // 2. Direction-aware: TWL INBOUND (bound='I') is NOT suspended!
    final inboundRes = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('o', 'D2', 22.3200, 114.1700),
        destination: _pt('d', 'D1', 22.3000, 114.1700),
        departureTime: DateTime(2026, 12, 28, 14, 0),
        disruptionOverlay: overlay,
        disruptionNow: observed.add(const Duration(minutes: 10)),
      ),
    );
    expect(inboundRes.itineraries.any((it) => it.transitLegs.single.routeCode == 'TWL'), isTrue);

    // 3. Auto-expiry TTL: at t + 20m, MTR 15m TTL expired (restored to primary!),
    //    while road 90m TTL is still active!
    final midRes = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('o', 'D1', 22.3000, 114.1700),
        destination: _pt('d', 'D2', 22.3200, 114.1700),
        departureTime: DateTime(2026, 12, 28, 14, 0),
        disruptionOverlay: overlay,
        disruptionNow: observed.add(const Duration(minutes: 20)),
      ),
    );
    expect(midRes.itineraries.any((it) => it.transitLegs.single.routeCode == 'TWL'), isTrue);
    final busMid = midRes.itineraries.firstWhere((it) => it.transitLegs.single.routeCode == '2');
    expect(busMid.disruptionWarnings, contains('Nathan Rd accident (slow)'));

    // 4. At t + 95m, BOTH expired -> zero warnings, zero penalty!
    final expiredRes = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('o', 'D1', 22.3000, 114.1700),
        destination: _pt('d', 'D2', 22.3200, 114.1700),
        departureTime: DateTime(2026, 12, 28, 14, 0),
        disruptionOverlay: overlay,
        disruptionNow: observed.add(const Duration(minutes: 95)),
      ),
    );
    expect(expiredRes.itineraries.every((it) => it.disruptionWarnings.isEmpty), isTrue);
    final busExpired = expiredRes.itineraries.firstWhere((it) => it.transitLegs.single.routeCode == '2');
    expect(busActive.rankingScoreSec - busExpired.rankingScoreSec, equals(420));
  });

  test('Low-freq xfer risk (headway >= 1200s) penalizes transfer leg only', () {
    final graph = RoutingGraph(
      stops: const [
        RoutingStop(stopUid: 'KMB:L1', operatorCode: 'KMB', mode: 'bus', stopCode: 'L1', nameZh: '甲', nameEn: 'L1', lat: 22.3000, lon: 114.1700),
        RoutingStop(stopUid: 'KMB:L2', operatorCode: 'KMB', mode: 'bus', stopCode: 'L2', nameZh: '乙', nameEn: 'L2', lat: 22.3100, lon: 114.1700),
        RoutingStop(stopUid: 'KMB:L3', operatorCode: 'KMB', mode: 'bus', stopCode: 'L3', nameZh: '丙', nameEn: 'L3', lat: 22.3200, lon: 114.1700),
      ],
      routes: const [
        RoutingRoute(routeUid: 'KMB:F1:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: 'F1', bound: 'O', svcType: '1'),
        RoutingRoute(routeUid: 'KMB:SLOW:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: 'SLOW', bound: 'O', svcType: '1'),
        RoutingRoute(routeUid: 'KMB:FAST:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: 'FAST', bound: 'O', svcType: '1'),
      ],
      routeStops: const [
        RoutingRouteStop(routeUid: 'KMB:F1:O:1', seq: 1, stopUid: 'KMB:L1'),
        RoutingRouteStop(routeUid: 'KMB:F1:O:1', seq: 2, stopUid: 'KMB:L2'),
        RoutingRouteStop(routeUid: 'KMB:SLOW:O:1', seq: 1, stopUid: 'KMB:L2'),
        RoutingRouteStop(routeUid: 'KMB:SLOW:O:1', seq: 2, stopUid: 'KMB:L3'),
        RoutingRouteStop(routeUid: 'KMB:FAST:O:1', seq: 1, stopUid: 'KMB:L2'),
        RoutingRouteStop(routeUid: 'KMB:FAST:O:1', seq: 2, stopUid: 'KMB:L3'),
      ],
      fareStages: const [
        RoutingFareStage(routeUid: 'KMB:F1:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 600),
        RoutingFareStage(routeUid: 'KMB:SLOW:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 400),
        RoutingFareStage(routeUid: 'KMB:FAST:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 600),
      ],
      frequencies: const [
        RoutingFrequency(routeUid: 'KMB:F1:O:1', serviceId: 'ALL', startTime: '06:00:00', endTime: '23:00:00', headwaySec: 1200),
        RoutingFrequency(routeUid: 'KMB:SLOW:O:1', serviceId: 'ALL', startTime: '06:00:00', endTime: '23:00:00', headwaySec: 1200),
        RoutingFrequency(routeUid: 'KMB:FAST:O:1', serviceId: 'ALL', startTime: '06:00:00', endTime: '23:00:00', headwaySec: 900),
      ],
    );
    final res = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('o', 'L1', 22.3000, 114.1700),
        destination: _pt('d', 'L3', 22.3200, 114.1700),
        departureTime: DateTime(2026, 12, 28, 14, 0),
      ),
    );
    final slowIt = res.itineraries.firstWhere((it) => it.transitLegs.last.routeCode == 'SLOW');
    final fastIt = res.itineraries.firstWhere((it) => it.transitLegs.last.routeCode == 'FAST');

    // First leg (even at headway 1200s) is NOT penalized as a transfer miss-risk.
    expect(slowIt.transitLegs.first.cautionBadges, isNot(contains('Low-freq xfer risk')));
    expect(fastIt.transitLegs.first.cautionBadges, isNot(contains('Low-freq xfer risk')));

    // Transfer leg at headway >= 1200s receives badge + +240s penalty; 900s does not.
    expect(slowIt.transitLegs.last.cautionBadges, contains('Low-freq xfer risk'));
    expect(slowIt.cautionBadges, contains('Low-freq xfer risk'));
    expect(fastIt.transitLegs.last.cautionBadges, isNot(contains('Low-freq xfer risk')));

    final waitDiff = slowIt.totalTimeSec - fastIt.totalTimeSec; // 600 - 450 = 150s
    // Unified weights: wait 1.5x (+75s extra on 150s waitDiff) + 240s low-freq penalty
    // and fare 75s/HK$1: slow HK$10 vs fast HK$12 -> -150s.
    expect(
      slowIt.rankingScoreSec - fastIt.rankingScoreSec,
      equals(waitDiff + (0.5 * waitDiff).round() + 240 - 150),
    );
  });

  test('Duplicate disruption notice message text is not double-counted in scoring', () {
    final graph = RoutingGraph(
      stops: const [
        RoutingStop(stopUid: 'KMB:X1', operatorCode: 'KMB', mode: 'bus', stopCode: 'X1', nameZh: '甲', nameEn: 'X1', lat: 22.3000, lon: 114.1700),
        RoutingStop(stopUid: 'KMB:X2', operatorCode: 'KMB', mode: 'bus', stopCode: 'X2', nameZh: '乙', nameEn: 'X2', lat: 22.3200, lon: 114.1700),
      ],
      routes: const [
        RoutingRoute(routeUid: 'KMB:9:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '9', bound: 'O', svcType: '1'),
      ],
      routeStops: const [
        RoutingRouteStop(routeUid: 'KMB:9:O:1', seq: 1, stopUid: 'KMB:X1'),
        RoutingRouteStop(routeUid: 'KMB:9:O:1', seq: 2, stopUid: 'KMB:X2'),
      ],
      fareStages: const [
        RoutingFareStage(routeUid: 'KMB:9:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 500),
      ],
    );
    final observed = DateTime.utc(2026, 12, 28, 6, 0);
    final overlay = DisruptionOverlay(
      notices: [
        DisruptionNotice.roadIncident(
          id: 'dup1',
          message: 'Slow traffic',
          observedAt: observed,
          routeCode: '9',
          delayPenaltySec: 180,
        ),
        DisruptionNotice.roadIncident(
          id: 'dup2',
          message: 'Slow traffic',
          observedAt: observed,
          routeCode: '9',
          delayPenaltySec: 120,
        ),
      ],
    );
    final base = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('o', 'X1', 22.3000, 114.1700),
        destination: _pt('d', 'X2', 22.3200, 114.1700),
        departureTime: DateTime(2026, 12, 28, 14, 0),
      ),
    ).itineraries.single;
    final disrupted = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('o', 'X1', 22.3000, 114.1700),
        destination: _pt('d', 'X2', 22.3200, 114.1700),
        departureTime: DateTime(2026, 12, 28, 14, 0),
        disruptionOverlay: overlay,
        disruptionNow: observed.add(const Duration(minutes: 5)),
      ),
    ).itineraries.single;

    // Exact sum 180 + 120 = 300s (NOT 600s from message-string rematching!).
    expect(disrupted.transitLegs.single.disruptionDelaySec, equals(300));
    expect(disrupted.rankingScoreSec - base.rankingScoreSec, equals(300));
  });
}
