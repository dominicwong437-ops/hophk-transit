import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/routing.dart';

import 'support/itinerary_fixtures.dart';

final depart = DateTime(2027, 1, 6, 8, 0);

void main() {
  const ev = ItineraryEvaluator();

  test('time, clocks, fare and generalized cost are assembled once', () {
    final it = ev.evaluate([
      WalkDraft(wLeg('ORIG', 'A', 300)),
      TransitDraft(tLeg(wait: 120, ride: 600, fare: null), baseFareCents: 1000),
      WalkDraft(wLeg('B', 'DEST', 180)),
    ], EvaluationContext(departTime: depart))!;
    expect(it.totalTimeSec, 1200);
    final leg = it.transitLegs.single;
    expect(leg.boardClock, depart.add(const Duration(seconds: 420)));
    expect(leg.alightClock, depart.add(const Duration(seconds: 1020)));
    expect(it.totalFareCents, 1000);
    expect(it.totalWalkSec, 480);
    // Unified generalized cost: 1200 + 150 boarding + 0.5*120 wait + 75*10 fare + 0.2*480 piecewise walk = 2256
    expect(it.generalizedCostSec, 2256);
    expect(ItineraryEvaluator.checkInvariants(it, departTime: depart, undiscountedCents: 1000), isEmpty);
  });

  test('congestion and transfer buffer enter leg time and clocks', () {
    final it = ev.evaluate([
      WalkDraft(wLeg('ORIG', 'A', 60)),
      TransitDraft(tLeg(from: 'A', to: 'B', wait: 100, ride: 600), baseFareCents: 500),
      WalkDraft(wLeg('B', 'C', 120, transfer: true)),
      TransitDraft(tLeg(code: '2', from: 'C', to: 'D', wait: 200, ride: 300), baseFareCents: 400),
    ], EvaluationContext(
      departTime: depart,
      transferBufferSec: 60,
      congestionResolver: (d, _) => d.leg.routeCode == '1' ? 90 : 0,
    ))!;
    final l1 = it.transitLegs[0], l2 = it.transitLegs[1];
    expect(l1.inVehicleSec, 690);
    expect(l1.peakCongestionSec, 90);
    expect(l2.waitSec, 260); // 200 + 60 buffer
    expect(it.totalTimeSec, 60 + 100 + 690 + 120 + 260 + 300);
    expect(l2.alightClock, depart.add(Duration(seconds: it.totalTimeSec)));
    expect(it.transfers, 1);
  });

  test('BBI saving equals undiscounted minus final and is leg-consistent', () {
    final it = ev.evaluate([
      TransitDraft(tLeg(from: 'A', to: 'B'), baseFareCents: 700),
      TransitDraft(tLeg(code: '2', from: 'B', to: 'C'), baseFareCents: 600),
    ], EvaluationContext(
      departTime: depart,
      bbiApplier: (legs) => const [
        BbiLegOutcome(fareCents: 700),
        BbiLegOutcome(fareCents: 100, bbiAppliedCents: 500),
      ],
    ))!;
    expect(it.totalFareCents, 800);
    expect(it.totalBbiSavedCents, 1300 - 800);
  });

  test('inconsistent BBI (fare reduced without recorded saving) fails loudly in debug', () {
    expect(
      () => ev.evaluate([
        TransitDraft(tLeg(from: 'A', to: 'B'), baseFareCents: 700),
      ], EvaluationContext(
        departTime: depart,
        bbiApplier: (_) => const [BbiLegOutcome(fareCents: 400, bbiAppliedCents: 0)],
      )),
      throwsA(isA<AssertionError>()),
    );
  });

  test('unknown wait is 0 and tagged, never fabricated', () {
    final it = ev.evaluate([
      TransitDraft(tLeg(wait: 600), baseFareCents: 500),
    ], EvaluationContext(departTime: depart, waitResolver: (_, _) => const WaitEstimate(0, unknown: true)))!;
    expect(it.transitLegs.single.waitSec, 0);
    expect(it.tags, contains(ItineraryTag.waitUnknown));
  });

  test('unknown base fare gives null total, never 0', () {
    final it = ev.evaluate([
      TransitDraft(tLeg(from: 'A', to: 'B'), baseFareCents: 500),
      TransitDraft(tLeg(code: '2', from: 'B', to: 'C'), baseFareCents: null),
    ], EvaluationContext(departTime: depart))!;
    expect(it.totalFareCents, isNull);
    expect(it.fareStatus, FareStatus.partial);
    expect(it.knownFareSubtotalCents, 500);
  });

  test('checkInvariants detects discontinuity and seq order', () {
    final bad = JourneyItinerary(
      legs: [tLeg(from: 'A', to: 'B', fromSeq: 5, toSeq: 3), tLeg(code: '2', from: 'X', to: 'C')],
      totalTimeSec: 1440,
      totalWalkMeters: 0,
      totalWalkSec: 0,
      transfers: 1,
      signature: 's',
    );
    final v = ItineraryEvaluator.checkInvariants(bad, departTime: depart);
    expect(v.any((m) => m.startsWith('I4')), isTrue);
    expect(v.any((m) => m.startsWith('I5')), isTrue);
  });
}
