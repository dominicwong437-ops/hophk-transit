import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/ferry_variant_logic.dart';
import 'package:hophk_transit/routing/routing_models.dart';
import 'package:hophk_transit/routing/walk_penalty.dart';
import 'package:hophk_transit/ui/itinerary_presenter.dart';
import 'package:hophk_transit/ui/timeline_formatters.dart';
import 'package:hophk_transit/ui/widgets/operator_badge.dart';

final RegExp _forbiddenTokens = RegExp(r"\bETA\b|HK\$|\d'");

Iterable<String> _allStrings(ItineraryViewModel vm) sync* {
  yield vm.departureClockLabel;
  yield vm.arrivalClockLabel;
  yield vm.fareLabel;
  yield vm.countdownLabel;
  yield vm.boardingStopName;
  yield vm.summaryLine;
  if (vm.originLabel != null) yield vm.originLabel!;
  if (vm.destinationLabel != null) yield vm.destinationLabel!;
  for (final s in vm.segments) {
    yield s.durationLabel;
    if (s.label != null) yield s.label!;
  }
  for (final l in vm.legs) {
    yield l.startTimeLabel;
    yield l.endTimeLabel;
    yield l.arriveStopTimeLabel;
    yield l.fromStopName;
    yield l.toStopName;
    yield l.badgeLabel;
    yield l.directionLabel;
    yield l.durationLabel;
    yield l.fareLabel;
    yield l.departureLabel;
    if (l.platformLabel != null) yield l.platformLabel!;
    if (l.extraSlotText != null) yield l.extraSlotText!;
    if (l.sectionFareNote != null) yield l.sectionFareNote!;
    if (l.transferLabel != null) yield l.transferLabel!;
  }
}

TransitLeg _leg({
  required String op,
  required String mode,
  required String code,
  String from = 'S1',
  String to = 'S2',
  int waitSec = 180,
  int rideSec = 600,
  int? fareCents = 850,
  bool fareKnown = true,
  int bbiAppliedCents = 0,
  int? headwaySec = 600,
  bool headwayEstimated = true,
  DateTime? boardClock,
  DateTime? alightClock,
}) {
  return TransitLeg(
    routeUid: '$op:$code:O:1',
    operatorCode: op,
    mode: mode,
    routeCode: code,
    bound: 'O',
    routeClass: op == 'AEL' ? RouteClass.airport : RouteClass.regular,
    fromStopUid: from,
    fromStopName: '上車站',
    fromSeq: 1,
    toStopUid: to,
    toStopName: '落車站',
    toSeq: 6,
    waitSec: waitSec,
    inVehicleSec: rideSec,
    fareCents: fareCents,
    fareKnown: fareKnown,
    bbiAppliedCents: bbiAppliedCents,
    headwaySec: headwaySec,
    headwayEstimated: headwayEstimated,
    boardClock: boardClock,
    alightClock: alightClock,
  );
}

void main() {
  final depart = DateTime(2027, 1, 6, 8, 30);
  const presenter = ItineraryPresenter();

  group('canonical formatters', () {
    test('formatFare / formatDepartures / formatLegDuration / formatWalkSummary', () {
      expect(formatFare(null), '--');
      expect(formatFare(850), '\$8.5');
      expect(formatFare(0), '\$0.0');
      expect(formatDepartures([3, 6, 9, 12]), '3 · 6 · 9 分');
      expect(formatDepartures(const []), '');
      expect(formatLegDuration(480), '8 分');
      expect(formatWalkSummary(240, 280), '4 分 · 280 米');
      expect(formatWalkSummary(180, 0), '3 分');
      expect(formatTransitLegFareLabel(fareKnown: false, fareCents: null), '--');
      expect(formatTransitLegFareLabel(fareKnown: true, fareCents: 0, bbiAppliedCents: 500), '轉乘免費');
      expect(formatTransferLabel(isMtrInterchange: true, isSameStopGroup: false, fromStopId: 'A', toStopId: 'B'), '站內');
      expect(formatTransferLabel(isMtrInterchange: false, isSameStopGroup: true, fromStopId: 'A', toStopId: 'B'), '同站');
      expect(formatTransferLabel(isMtrInterchange: false, isSameStopGroup: false, fromStopId: 'A', toStopId: 'B'), '步行');
    });
  });

  group('ItineraryPresenter across all 7 transit modes', () {
    final cases = <(String, String, String, TransitModePictogram)>[
      ('KMB', 'bus', '60X', TransitModePictogram.doubleDeckerBus),
      ('GMB', 'gmb', 'NT-403', TransitModePictogram.minibus),
      ('MTR', 'mtr', 'TWL', TransitModePictogram.mtrTrain),
      ('AEL', 'ael', 'AEL', TransitModePictogram.mtrTrain),
      ('LRT', 'lrt', '505', TransitModePictogram.lrt),
      ('TRAM', 'tram', 'TRAM', TransitModePictogram.tram),
      ('FERRY', 'ferry', '7005', TransitModePictogram.ferry),
    ];

    for (final (op, mode, code, expectedPic) in cases) {
      test('$op/$mode uses modeStyles, consumes pre-evaluated clocks, zero forbidden tokens', () {
        final board = depart.add(const Duration(minutes: 3));
        final alight = board.add(const Duration(minutes: 12));
        final tLeg = _leg(
          op: op,
          mode: mode,
          code: code,
          waitSec: 180,
          rideSec: 720,
          boardClock: board,
          alightClock: alight,
        );
        final it = JourneyItinerary(
          legs: [tLeg],
          totalTimeSec: 900,
          totalWalkMeters: 0,
          totalWalkSec: 0,
          transfers: 0,
          totalFareCents: 850,
          signature: '$op:$code',
        );
        final vm = presenter.present(
          it,
          PresentationContext(
            departTime: depart,
            now: depart,
            stopNameZh: (_, fallback) => fallback,
            selectedFerryVariant: op == 'FERRY'
                ? const FerryVariantOption(
                    variantCode: 'ORD',
                    fareClass: 'STD',
                    label: '普通船',
                    fareCents: 850,
                    waitSec: 180,
                    sailingSec: 720,
                    nextSailingLabel: '下班 08:45',
                  )
                : null,
            legEtas: {
              '${tLeg.routeUid}|${tLeg.fromStopUid}': LegEtaSnapshot(
                etaTimes: [depart.add(const Duration(minutes: 3)), depart.add(const Duration(minutes: 6))],
                isLive: true,
                checked: true,
                platform: op == 'MTR' ? '2' : null,
              ),
            },
          ),
        );

        expect(vm.segments.single.pictogram, expectedPic);
        final legVm = vm.legs.single;
        expect(legVm.pictogram, expectedPic);
        expect(legVm.startTimeLabel, '08:33');
        expect(legVm.endTimeLabel, '08:45');
        expect(legVm.arriveStopTimeLabel, '08:30');
        expect(legVm.departureSource, DepartureSource.live);
        expect(legVm.departureLabel, '3 · 6 分');
        expect(legVm.fareLabel, '\$8.5');
        if (op == 'FERRY') {
          expect(legVm.extraSlotText, '普通船 · 下班 08:45');
        }
        if (op == 'MTR') {
          expect(legVm.platformLabel, '2 號月台');
        }
        for (final s in _allStrings(vm)) {
          expect(_forbiddenTokens.hasMatch(s), isFalse, reason: 'Forbidden token in "$s" for $op/$mode');
        }
      });
    }
  });

  test('waitUnknown, tight transfer, BBI free leg, JoyYou total, and walk facility chips', () {
    final w = const WalkLeg(
      fromId: 'ORIG',
      toId: 'S1',
      fromLabel: '起點',
      toLabel: '甲站',
      distanceMeters: 280,
      durationSec: 240,
      distanceSource: WalkDistanceSource.estimated,
      hardSlope: true,
    );
    final l1 = _leg(op: 'KMB', mode: 'bus', code: '58M', from: 'S1', to: 'S2', waitSec: 0, headwaySec: null, headwayEstimated: false, fareCents: 200);
    final l2 = _leg(op: 'KMB', mode: 'bus', code: '235', from: 'S2', to: 'S3', waitSec: 60, headwaySec: null, headwayEstimated: false, fareCents: 0, bbiAppliedCents: 500);
    final it = JourneyItinerary(
      legs: [w, l1, l2],
      totalTimeSec: 240 + 600 + 60 + 600,
      totalWalkMeters: 280,
      totalWalkSec: 240,
      transfers: 1,
      fareProfile: FareProfile.joyYou,
      totalFareCents: 200,
      tags: const {ItineraryTag.waitUnknown},
      signature: 'test',
    );
    final vm = presenter.present(
      it,
      PresentationContext(
        departTime: depart,
        now: depart,
        stopNameZh: (_, f) => f,
        walkPenalties: const {
          'S1': WalkPenaltyProfile(signalized: 1, footbridge: 1),
        },
      ),
    );
    expect(vm.fareLabel, '長者優惠 \$2.0');
    expect(vm.legs.first.durationLabel, '4 分 · 280 米');
    expect(vm.legs.first.walkFacilityTags, [WalkFacilityTag.traffic, WalkFacilityTag.stairs, WalkFacilityTag.slope]);
    final transit1 = vm.legs.firstWhere((l) => l.transitLegIndex == 0);
    final transit2 = vm.legs.firstWhere((l) => l.transitLegIndex == 1);
    expect(transit1.departureSource, DepartureSource.unknown);
    expect(transit1.departureLabel, '班次未提供');
    expect(transit2.isTight, isTrue);
    expect(transit2.fareLabel, '轉乘免費');
    for (final s in _allStrings(vm)) {
      expect(_forbiddenTokens.hasMatch(s), isFalse, reason: 'Forbidden token in "$s"');
    }
  });
}
