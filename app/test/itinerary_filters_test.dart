import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/routing.dart';

import 'support/itinerary_fixtures.dart';

void main() {
  test('dedupe keeps lowest cost per route sequence regardless of board/alight stop', () {
    final a = mkIt(time: 1000, cost: 1200, from: 'A', to: 'B');
    final b = mkIt(time: 1000, cost: 1100, from: 'A2', to: 'B2'); // same route sequence
    final c = mkIt(time: 900, code: 'Y');
    final out = dedupeByRouteSequence([a, b, c]);
    expect(out, [b, c]);
  });

  group('dropMarginalTransfers', () {
    JourneyItinerary a(int time, {int fare = 800}) => mkIt(time: time, fare: fare, legs: 2);
    test('boundary: delta = max(300s, 15%)', () {
      // 15% of 3000 = 450 > 300 → B up to 3450 s dominates
      expect(dropMarginalTransfers([a(3000), mkIt(time: 3450, fare: 900, code: 'B')]).length, 1);
      expect(dropMarginalTransfers([a(3000), mkIt(time: 3451, fare: 900, code: 'B')]).length, 2);
      // short trip: 15% of 1000 = 150 < 300 → 300 floor
      expect(dropMarginalTransfers([a(1000), mkIt(time: 1300, fare: 800, code: 'B')]).length, 1);
      expect(dropMarginalTransfers([a(1000), mkIt(time: 1301, fare: 800, code: 'B')]).length, 2);
    });
    test('boundary: fare within HK\$1', () {
      expect(dropMarginalTransfers([a(1000), mkIt(time: 1000, fare: 900, code: 'B')]).length, 1);
      expect(dropMarginalTransfers([a(1000), mkIt(time: 1000, fare: 901, code: 'B')]).length, 2);
    });
    test('unknown fare never justifies a drop', () {
      expect(dropMarginalTransfers([a(1000), mkIt(time: 900, fare: null, code: 'B')]).length, 2);
    });
  });

  group('suppressShortWalkTransfers', () {
    const o = (lat: 22.30, lon: 114.17);
    const d = (lat: 22.30, lon: 114.18);
    final coords = <String, LatLon>{
      'fwdB': (lat: 22.30, lon: 114.172),
      'fwdA': (lat: 22.30, lon: 114.178),
      'revB': (lat: 22.30, lon: 114.178),
      'revA': (lat: 22.30, lon: 114.172),
      'offA': (lat: 22.3055, lon: 114.176), // ~56° off the O→D bearing
      'nearA': (lat: 22.301, lon: 114.176), // ~15° off
    };
    LatLon? loc(String id) => coords[id];
    List<JourneyItinerary> run(List<JourneyItinerary> xs, {int? walk = 600}) =>
        suppressShortWalkTransfers(xs, directWalkSec: walk, origin: o, destination: d, locate: loc);

    test('inactive above 10 minutes or when unknown', () {
      final xs = [mkIt(time: 500, legs: 2)];
      expect(run(xs, walk: 601), xs);
      expect(run(xs, walk: null), xs);
    });
    test('<=10 min: walk stays first, >=2-leg dropped, 1-leg only along the corridor without backtrack', () {
      final w = walkOnly(540);
      final fwd = mkIt(time: 400, code: 'F', from: 'fwdB', to: 'fwdA');
      final rev = mkIt(time: 400, code: 'R', from: 'revB', to: 'revA');
      final off = mkIt(time: 400, code: 'O', from: 'fwdB', to: 'offA');
      final near = mkIt(time: 400, code: 'N', from: 'fwdB', to: 'nearA');
      final two = mkIt(time: 300, legs: 2, code: 'T');
      final out = run([two, fwd, rev, off, near, w]);
      expect(out.first, same(w));
      expect(out, containsAll([fwd, near]));
      expect(out.contains(rev), isFalse);
      expect(out.contains(off), isFalse);
      expect(out.contains(two), isFalse);
    });
  });

  group('guardDetours', () {
    test('>=3 options within threshold: drop the rest', () {
      final xs = [for (final t in [1000, 1100, 1200, 2500]) mkIt(time: t, code: '$t')];
      expect(guardDetours(xs).map((i) => i.totalTimeSec), [1000, 1100, 1200]);
    });
    test('<3 within threshold: keep but tag detour', () {
      final xs = [for (final t in [1000, 1100, 2500]) mkIt(time: t, code: '$t')];
      final out = guardDetours(xs);
      expect(out.length, 3);
      expect(out.last.tags, contains(ItineraryTag.detour));
      expect(out.first.tags, isEmpty);
    });
    test('threshold = min(1.8x, +30min): boundaries', () {
      // best 600 → 1080 ; best 3000 → 4800
      final s = [for (final t in [600, 700, 800, 1080, 1081]) mkIt(time: t, code: '$t')];
      expect(guardDetours(s).map((i) => i.totalTimeSec), [600, 700, 800, 1080]);
      final l = [for (final t in [3000, 3100, 3200, 4800, 4801]) mkIt(time: t, code: '$t')];
      expect(guardDetours(l).map((i) => i.totalTimeSec), [3000, 3100, 3200, 4800]);
    });
  });

  test('premium rule tags only overpriced premium options that have a close non-premium alternative', () {
    final cheapSlow = mkIt(time: 1100, fare: 500, code: 'N');
    final premiumPricey = mkIt(time: 1000, fare: 1000, code: 'P', cls: RouteClass.airport);
    final premiumCheap = mkIt(time: 1000, fare: 400, code: 'Q', cls: RouteClass.airport);
    final out = applyPremiumFareRule([cheapSlow, premiumPricey, premiumCheap], sameSide: false);
    expect(out[1].tags, contains(ItineraryTag.higherFare));
    expect(out[2].tags, isNot(contains(ItineraryTag.higherFare)));
    final far = mkIt(time: 1000, fare: 1000, code: 'P', cls: RouteClass.airport);
    final slowNon = mkIt(time: 1300, fare: 500, code: 'N'); // 1300 > 1000*1.25
    expect(applyPremiumFareRule([slowNon, far], sameSide: false)[1].tags, isEmpty);
  });

  test('demoteDisrupted tags suspended itineraries and moves them last', () {
    final bad = mkIt(time: 500, suspended: true, code: 'S');
    final ok = mkIt(time: 900, code: 'K');
    final out = demoteDisrupted([bad, ok]);
    expect(out.first, same(ok));
    expect(out.last.tags, contains(ItineraryTag.disrupted));
  });
}
