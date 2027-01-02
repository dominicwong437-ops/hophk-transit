import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/routing.dart';

import 'support/itinerary_fixtures.dart';

void main() {
  test('Pareto frontier only when enough results exist', () {
    final a = mkIt(time: 100, fare: 500, code: 'A');
    final b = mkIt(time: 200, fare: 300, code: 'B');
    final c = mkIt(time: 300, fare: 600, code: 'C', legs: 2); // dominated by a
    final out = selectItineraries([c, b, a], minResults: 2);
    expect(out, [a, b]);
  });

  test('fills to minResults preferring unseen route families', () {
    final a = mkIt(time: 100, fare: 100, code: 'A');
    // all dominated by a; two share family A2, one is a new family Z
    final a2 = mkIt(time: 150, fare: 200, code: 'A');
    final a3 = mkIt(time: 160, fare: 200, code: 'A', from: 'P', to: 'Q');
    final z = mkIt(time: 400, fare: 900, code: 'Z');
    final out = selectItineraries([a, a2, a3, z], minResults: 2);
    expect(out.length, 2);
    expect(out, contains(z));
  });

  test('single comparator: disrupted last, then cost, time, fare', () {
    final d = mkIt(time: 10, code: 'D', suspended: true).copyWith(tags: {ItineraryTag.disrupted});
    final x = mkIt(time: 300, cost: 300, fare: 500, code: 'X');
    final y = mkIt(time: 200, cost: 300, fare: 900, code: 'Y');
    final z = mkIt(time: 200, cost: 300, fare: 400, code: 'Z');
    final out = [d, x, y, z]..sort(compareItineraries);
    expect(out, [z, y, x, d]);
  });

  test('caps at maxResults', () {
    final xs = [for (var i = 0; i < 20; i++) mkIt(time: 100 + i, fare: 1000 - i * 10, code: 'R$i')];
    expect(selectItineraries(xs, minResults: 3, maxResults: 7).length, 7);
  });

  test('disrupted options never displace healthy ones while enough healthy exist', () {
    final good = [for (var i = 0; i < 5; i++) mkIt(time: 500 + i, fare: 900 - i * 10, code: 'G$i')];
    final bad = mkIt(time: 100, code: 'B', suspended: true).copyWith(tags: {ItineraryTag.disrupted});
    final out = selectItineraries([...good, bad], minResults: 5);
    expect(out.contains(bad), isFalse);
  });
}
