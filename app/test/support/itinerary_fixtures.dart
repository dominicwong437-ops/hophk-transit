import 'package:hophk_transit/routing/routing.dart';

TransitLeg tLeg({
  String op = 'KMB',
  String code = '1',
  String bound = 'O',
  String from = 'A',
  String to = 'B',
  int fromSeq = 1,
  int toSeq = 5,
  int wait = 120,
  int ride = 600,
  int? fare = 500,
  RouteClass cls = RouteClass.regular,
  bool suspended = false,
  String mode = 'BUS',
}) =>
    TransitLeg(
      routeUid: '$op:$code:$bound',
      operatorCode: op,
      mode: mode,
      routeCode: code,
      bound: bound,
      routeClass: cls,
      fromStopUid: from,
      fromStopName: from,
      fromSeq: fromSeq,
      toStopUid: to,
      toStopName: to,
      toSeq: toSeq,
      waitSec: wait,
      inVehicleSec: ride,
      fareCents: fare,
      fareKnown: fare != null,
      isSuspended: suspended,
    );

WalkLeg wLeg(String from, String to, int sec, {bool transfer = false, double meters = 100}) => WalkLeg(
      fromId: from,
      toId: to,
      fromLabel: from,
      toLabel: to,
      distanceMeters: meters,
      durationSec: sec,
      distanceSource: WalkDistanceSource.estimated,
      isTransfer: transfer,
    );

/// Hand-built evaluated itinerary for filter/selector tests. Transit leg stop ids are
/// `from`/`to`; time/cost/fare are set directly (no evaluator involved).
JourneyItinerary mkIt({
  required int time,
  int? fare = 500,
  int? cost,
  int legs = 1,
  String code = 'X',
  String op = 'KMB',
  String bound = 'O',
  String from = 'A',
  String to = 'B',
  bool suspended = false,
  RouteClass cls = RouteClass.regular,
  Set<ItineraryTag> tags = const {},
}) {
  final ls = <JourneyLeg>[
    for (var i = 0; i < legs; i++)
      tLeg(
        op: op,
        code: legs == 1 ? code : '$code$i',
        bound: bound,
        from: i == 0 ? from : 'M$i',
        to: i == legs - 1 ? to : 'M${i + 1}',
        suspended: suspended,
        cls: cls,
      ),
  ];
  return JourneyItinerary(
    legs: ls,
    totalTimeSec: time,
    generalizedCostSec: cost ?? time,
    totalWalkMeters: 0,
    totalWalkSec: 0,
    transfers: legs > 0 ? legs - 1 : 0,
    totalFareCents: fare,
    fareStatus: fare == null ? FareStatus.unknown : FareStatus.known,
    hasPremiumRoute: cls != RouteClass.regular,
    signature: '$op:$code:$bound:$from>$to:$legs:$time',
    tags: tags,
  );
}

JourneyItinerary walkOnly(int sec) => JourneyItinerary(
      legs: [wLeg('O', 'D', sec)],
      totalTimeSec: sec,
      generalizedCostSec: sec,
      totalWalkMeters: 100,
      totalWalkSec: sec,
      transfers: 0,
      totalFareCents: 0,
      signature: 'walk:$sec',
    );
