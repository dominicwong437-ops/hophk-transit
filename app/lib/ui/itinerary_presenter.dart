// Pure-Dart presentation layer for Journey Planner itineraries (Batch 2A, RC5).
//
// Rules:
// - ZERO BuildContext dependency; callers pass [PresentationContext].
// - ONE [modeStyles] table covering all 7 transit modes (BUS, GMB, MTR, AEL, LRT, TRAM, FERRY).
// - Zero `if (isFerry)` layout branches; ferry sailing text lives in [ModeStyle.extraSlotBuilder].
// - Consumes pre-evaluated `boardClock` / `alightClock` / `waitSec` / `inVehicleSec` directly.
// - Never outputs `ETA`, `HK$`, or prime marks `'` in any rendered string.

import 'package:material_ui/material_ui.dart';

import '../routing/ferry_variant_logic.dart';
import '../routing/mtr_exit_recommender.dart';
import '../routing/routing_models.dart';
import '../routing/schedule_and_fare.dart';
import '../routing/walk_penalty.dart';
import 'theme/hophk_theme.dart';
import 'timeline_formatters.dart';
import 'widgets/operator_badge.dart';

enum TransitMode { bus, gmb, mtr, ael, lrt, tram, ferry }

TransitMode resolveTransitMode(String operatorCode, String mode) {
  final op = operatorCode.trim().toUpperCase();
  final m = mode.trim().toLowerCase();
  if (op == 'AEL' || m == 'ael') return TransitMode.ael;
  if (op == 'MTR' || m == 'mtr' || m == 'rail') return TransitMode.mtr;
  if (op == 'LRT' || m == 'lrt') return TransitMode.lrt;
  if (op == 'TRAM' || m == 'tram') return TransitMode.tram;
  if (op == 'FERRY' || m == 'ferry') return TransitMode.ferry;
  if (op == 'GMB' || m == 'gmb' || m == 'minibus') return TransitMode.gmb;
  return TransitMode.bus;
}

enum DepartureSource { live, timetable, estimated, unknown }

enum WalkFacilityTag { traffic, stairs, slope }

extension WalkFacilityTagUi on WalkFacilityTag {
  IconData get icon => switch (this) {
        WalkFacilityTag.traffic => Icons.traffic_rounded,
        WalkFacilityTag.stairs => Icons.stairs_rounded,
        WalkFacilityTag.slope => Icons.terrain_rounded,
      };

  String get label => switch (this) {
        WalkFacilityTag.traffic => '過馬路',
        WalkFacilityTag.stairs => '天橋／隧道',
        WalkFacilityTag.slope => '斜路／梯級',
      };
}

class ModeStyle {
  const ModeStyle({
    required this.pictogram,
    required this.colorFor,
    required this.foregroundFor,
    required this.labelFor,
    required this.defaultDepartureSource,
    this.extraSlotBuilder,
  });

  final TransitModePictogram pictogram;
  final Color Function(String operatorCode, String routeCode) colorFor;
  final Color Function(String operatorCode, String routeCode) foregroundFor;
  final String Function(String operatorCode, String routeCode) labelFor;
  final DepartureSource defaultDepartureSource;
  final String? Function(TransitLeg leg, FerryVariantOption? selectedFerryVariant)?
      extraSlotBuilder;
}

Color _operatorColor(String op, String _) => HopHkTheme.operatorColor(op);
Color _operatorFg(String op, String _) => HopHkTheme.operatorForeground(op);
Color _mtrColor(String _, String code) => HopHkTheme.mtrLineColor(code);
Color _mtrFg(String _, String code) => HopHkTheme.mtrLineForeground(code);

String _busLabel(String op, String code) =>
    formatTransitBadgeLabel(operatorCode: op, routeCode: code);
String _gmbLabel(String op, String code) =>
    formatTransitBadgeLabel(operatorCode: op, routeCode: code, mode: 'gmb');
String _mtrLabel(String op, String code) =>
    formatTransitBadgeLabel(operatorCode: op, routeCode: code, mode: 'mtr');
String _aelLabel(String op, String code) =>
    formatTransitBadgeLabel(operatorCode: op, routeCode: code, mode: 'ael');
String _lrtLabel(String op, String code) =>
    formatTransitBadgeLabel(operatorCode: op, routeCode: code, mode: 'lrt');
String _tramLabel(String op, String code) =>
    formatTransitBadgeLabel(operatorCode: op, routeCode: code, mode: 'tram');
String _ferryLabel(String op, String code) =>
    formatTransitBadgeLabel(operatorCode: op, routeCode: code, mode: 'ferry');

String? _ferryExtraSlot(TransitLeg _, FerryVariantOption? selected) {
  final note = selected?.nextSailingLabel?.trim();
  if (note == null || note.isEmpty) return null;
  final label = selected!.label.trim();
  return label.isEmpty ? note : '$label · $note';
}

const Map<TransitMode, ModeStyle> modeStyles = {
  TransitMode.bus: ModeStyle(
    pictogram: TransitModePictogram.doubleDeckerBus,
    colorFor: _operatorColor,
    foregroundFor: _operatorFg,
    labelFor: _busLabel,
    defaultDepartureSource: DepartureSource.estimated,
  ),
  TransitMode.gmb: ModeStyle(
    pictogram: TransitModePictogram.minibus,
    colorFor: _operatorColor,
    foregroundFor: _operatorFg,
    labelFor: _gmbLabel,
    defaultDepartureSource: DepartureSource.estimated,
  ),
  TransitMode.mtr: ModeStyle(
    pictogram: TransitModePictogram.mtrTrain,
    colorFor: _mtrColor,
    foregroundFor: _mtrFg,
    labelFor: _mtrLabel,
    defaultDepartureSource: DepartureSource.estimated,
  ),
  TransitMode.ael: ModeStyle(
    pictogram: TransitModePictogram.mtrTrain,
    colorFor: _mtrColor,
    foregroundFor: _mtrFg,
    labelFor: _aelLabel,
    defaultDepartureSource: DepartureSource.timetable,
  ),
  TransitMode.lrt: ModeStyle(
    pictogram: TransitModePictogram.lrt,
    colorFor: _operatorColor,
    foregroundFor: _operatorFg,
    labelFor: _lrtLabel,
    defaultDepartureSource: DepartureSource.estimated,
  ),
  TransitMode.tram: ModeStyle(
    pictogram: TransitModePictogram.tram,
    colorFor: _operatorColor,
    foregroundFor: _operatorFg,
    labelFor: _tramLabel,
    defaultDepartureSource: DepartureSource.estimated,
  ),
  TransitMode.ferry: ModeStyle(
    pictogram: TransitModePictogram.ferry,
    colorFor: _operatorColor,
    foregroundFor: _operatorFg,
    labelFor: _ferryLabel,
    defaultDepartureSource: DepartureSource.timetable,
    extraSlotBuilder: _ferryExtraSlot,
  ),
};

class LegEtaSnapshot {
  const LegEtaSnapshot({
    this.etaTimes = const [],
    this.isLive = false,
    this.checked = false,
    this.platform,
    this.earliestBoardTime,
    this.estBoardTime,
    this.estArrivalTime,
    this.isTight,
  });

  final List<DateTime> etaTimes;
  final bool isLive;
  final bool checked;
  final String? platform;
  final DateTime? earliestBoardTime;
  final DateTime? estBoardTime;
  final DateTime? estArrivalTime;
  final bool? isTight;
}

class PresentationContext {
  const PresentationContext({
    required this.departTime,
    required this.now,
    required this.stopNameZh,
    this.isCustomDeparture = false,
    this.legEtas = const {},
    this.selectedFerryVariant,
    this.originLabel,
    this.destinationLabel,
    this.isFastest = false,
    this.isCheapest = false,
    this.isTyphoonDemoted = false,
    this.walkPenalties = const {},
    this.mtrExitsByStation = const {},
    this.resolveCoord,
  });

  final DateTime departTime;
  final DateTime now;
  final String Function(String stopUid, String fallback) stopNameZh;
  final bool isCustomDeparture;

  /// Map keyed by `'${routeUid}|${fromStopUid}'`.
  final Map<String, LegEtaSnapshot> legEtas;
  final FerryVariantOption? selectedFerryVariant;
  final String? originLabel;
  final String? destinationLabel;
  final bool isFastest;
  final bool isCheapest;
  final bool isTyphoonDemoted;
  final Map<String, WalkPenaltyProfile> walkPenalties;
  final Map<String, List<MtrExitPoint>> mtrExitsByStation;
  final ({double lat, double lon})? Function(String nodeId)? resolveCoord;
}

class ItinerarySegmentViewModel {
  const ItinerarySegmentViewModel({
    required this.isWalk,
    required this.durationSec,
    required this.durationLabel,
    required this.color,
    required this.foregroundColor,
    this.mode,
    this.pictogram,
    this.label,
  });

  final bool isWalk;
  final int durationSec;
  final String durationLabel;
  final Color color;
  final Color foregroundColor;
  final TransitMode? mode;
  final TransitModePictogram? pictogram;
  final String? label;
}

class LegViewModel {
  const LegViewModel({
    required this.isWalk,
    required this.color,
    required this.foregroundColor,
    required this.startTimeLabel,
    required this.endTimeLabel,
    required this.arriveStopTimeLabel,
    required this.fromStopName,
    required this.toStopName,
    required this.badgeLabel,
    required this.directionLabel,
    required this.durationLabel,
    required this.fareLabel,
    this.mode,
    this.pictogram,
    this.platformLabel,
    this.stopCount,
    this.departureSource = DepartureSource.unknown,
    this.departureLabel = '',
    this.extraSlotText,
    this.sectionFareNote,
    this.transferLabel,
    this.isTight = false,
    this.walkFacilityTags = const [],
    this.statusTone = ServiceStatusTone.normal,
    this.transitLegIndex,
    this.sourceLegIndex = 0,
  });

  final bool isWalk;
  final Color color;
  final Color foregroundColor;
  final String startTimeLabel;
  final String endTimeLabel;
  final String arriveStopTimeLabel;
  final String fromStopName;
  final String toStopName;
  final String badgeLabel;
  final String directionLabel;
  final String durationLabel;
  final String fareLabel;
  final TransitMode? mode;
  final TransitModePictogram? pictogram;
  final String? platformLabel;
  final int? stopCount;
  final DepartureSource departureSource;
  final String departureLabel;
  final String? extraSlotText;
  final String? sectionFareNote;
  final String? transferLabel;
  final bool isTight;
  final List<WalkFacilityTag> walkFacilityTags;
  final ServiceStatusTone statusTone;

  /// Index inside `itinerary.transitLegs` (null for walk/synthetic transfer rows).
  final int? transitLegIndex;

  /// Index inside `itinerary.legs` (used to map back to callbacks).
  final int sourceLegIndex;
}

class ItineraryViewModel {
  const ItineraryViewModel({
    required this.totalMinutes,
    required this.departureClockLabel,
    required this.arrivalClockLabel,
    required this.fareLabel,
    required this.isFastest,
    required this.isCheapest,
    required this.hasSectionFare,
    required this.hasBbiDiscount,
    required this.totalBbiSavedCents,
    required this.statusTone,
    required this.countdownLabel,
    required this.boardingStopName,
    required this.transferCount,
    required this.summaryLine,
    required this.segments,
    required this.legs,
    this.originLabel,
    this.destinationLabel,
  });

  final int totalMinutes;
  final String departureClockLabel;
  final String arrivalClockLabel;
  final String fareLabel;
  final bool isFastest;
  final bool isCheapest;
  final bool hasSectionFare;
  final bool hasBbiDiscount;
  final int totalBbiSavedCents;
  final ServiceStatusTone statusTone;
  final String countdownLabel;
  final String boardingStopName;
  final int transferCount;
  final String summaryLine;
  final String? originLabel;
  final String? destinationLabel;
  final List<ItinerarySegmentViewModel> segments;
  final List<LegViewModel> legs;
}

String _hhMm(DateTime dt) =>
    '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';

String _etaKey(TransitLeg leg) => '${leg.routeUid}|${leg.fromStopUid}';

List<WalkFacilityTag> _walkTagsFor(
  WalkLeg leg,
  Map<String, WalkPenaltyProfile> walkPenalties,
) {
  final resTags = leg.walkResult?.tags;
  if (resTags != null && resTags.isNotEmpty) {
    final tags = <WalkFacilityTag>[];
    if (resTags.contains('traffic')) tags.add(WalkFacilityTag.traffic);
    if (resTags.contains('stairs')) tags.add(WalkFacilityTag.stairs);
    if (resTags.contains('slope') || leg.hardSlope) {
      tags.add(WalkFacilityTag.slope);
    }
    return tags;
  }
  final tags = <WalkFacilityTag>[];
  final fromProf = walkPenalties[leg.fromId];
  final toProf = walkPenalties[leg.toId];
  final hasTraffic = (fromProf?.signalized ?? 0) > 0 ||
      (fromProf?.zebra ?? 0) > 0 ||
      (toProf?.signalized ?? 0) > 0 ||
      (toProf?.zebra ?? 0) > 0;
  final hasStairs = (fromProf?.footbridge ?? 0) > 0 ||
      (fromProf?.subway ?? 0) > 0 ||
      (fromProf?.stairs ?? 0) > 0 ||
      (toProf?.footbridge ?? 0) > 0 ||
      (toProf?.subway ?? 0) > 0 ||
      (toProf?.stairs ?? 0) > 0;
  if (hasTraffic) tags.add(WalkFacilityTag.traffic);
  if (hasStairs) tags.add(WalkFacilityTag.stairs);
  if (leg.hardSlope) tags.add(WalkFacilityTag.slope);
  return tags;
}

bool _isSectionFareLeg(TransitLeg l) {
  if (l.fareSource == 'section') return true;
  if (l.fareSource.startsWith('fare_stage:two_way:')) {
    if (l.routeFullFareCents != null && l.adultFareCents != null) {
      return l.adultFareCents! < l.routeFullFareCents!;
    }
    return true;
  }
  if (l.fareSource.startsWith('fare_stage:one_way:') && l.fromSeq > 1) {
    if (l.routeFullFareCents != null && l.adultFareCents != null) {
      return l.adultFareCents! < l.routeFullFareCents!;
    }
    return true;
  }
  return false;
}

class ItineraryPresenter {
  const ItineraryPresenter();

  ItineraryViewModel present(JourneyItinerary it, PresentationContext ctx) {
    final totalMinutes = (it.totalTimeSec / 60).round().clamp(1, 999);
    final arrTime = ctx.departTime.add(Duration(seconds: it.totalTimeSec));
    final isJoyYou = it.fareProfile == FareProfile.joyYou;
    final String fareLabel;
    if (it.totalFareCents != null) {
      fareLabel = '${isJoyYou ? '長者優惠 ' : ''}${formatFare(it.totalFareCents)}';
    } else if (it.fareStatus == FareStatus.partial) {
      final knownSum = it.transitLegs
          .where((l) => l.fareKnown && l.fareCents != null)
          .fold<int>(0, (s, l) => s + l.fareCents!);
      fareLabel = knownSum > 0
          ? '${isJoyYou ? '長者優惠 ' : ''}${formatFare(knownSum)}+'
          : '--';
    } else {
      fareLabel = '--';
    }
    final hasSectionFare = it.transitLegs.any(_isSectionFareLeg);
    final totalBbiCents = it.transitLegs.fold<int>(0, (sum, l) {
      if (l.bbiAppliedCents <= 0) return sum;
      if (isJoyYou &&
          !l.concessionExcluded &&
          !l.deluxeConcessionExcluded &&
          l.adultFareCents != null &&
          l.fareCents != null) {
        final noBbiJoy = computeJoyYouFareCents(l.adultFareCents!);
        final saving = noBbiJoy - l.fareCents!;
        return sum + (saving > 0 ? saving : 0);
      }
      return sum + l.bbiAppliedCents;
    });

    final segments = it.legs.map((leg) {
      if (leg is WalkLeg) {
        return ItinerarySegmentViewModel(
          isWalk: true,
          durationSec: leg.durationSec,
          durationLabel: formatLegDuration(leg.durationSec),
          color: const Color(0xFF94A3B8),
          foregroundColor: const Color(0xFF64748B),
        );
      }
      final tLeg = leg as TransitLeg;
      final tMode = resolveTransitMode(tLeg.operatorCode, tLeg.mode);
      final style = modeStyles[tMode]!;
      return ItinerarySegmentViewModel(
        isWalk: false,
        mode: tMode,
        pictogram: style.pictogram,
        durationSec: tLeg.inVehicleSec,
        durationLabel: formatLegDuration(tLeg.inVehicleSec),
        color: style.colorFor(tLeg.operatorCode, tLeg.routeCode),
        foregroundColor: style.foregroundFor(tLeg.operatorCode, tLeg.routeCode),
        label: style.labelFor(tLeg.operatorCode, tLeg.routeCode),
      );
    }).toList(growable: false);

    final firstTransit = it.transitLegs.isNotEmpty ? it.transitLegs.first : null;
    final firstWalk =
        it.legs.isNotEmpty && it.legs.first is WalkLeg ? it.legs.first as WalkLeg : null;
    final boardingStopName = firstTransit != null
        ? ctx.stopNameZh(firstTransit.fromStopUid, firstTransit.fromStopName)
        : '';

    var statusTone = ServiceStatusTone.normal;
    var countdownLabel = '';
    if (firstTransit != null) {
      if (firstTransit.isSuspended) {
        statusTone = ServiceStatusTone.red;
      } else if (firstTransit.disruptionWarnings.isNotEmpty ||
          firstTransit.disruptionDelaySec > 0 ||
          ctx.isTyphoonDemoted) {
        statusTone = ServiceStatusTone.amber;
      }
      final firstArrive = firstTransit.boardClock != null
          ? firstTransit.boardClock!.subtract(Duration(seconds: firstTransit.waitSec))
          : ctx.departTime.add(Duration(seconds: firstWalk?.durationSec ?? 0));
      final firstEta = ctx.legEtas[_etaKey(firstTransit)];
      final firstCutoff = firstEta?.earliestBoardTime ??
          (firstWalk != null
              ? firstArrive.add(const Duration(seconds: 30))
              : firstArrive);
      final catchable = (!ctx.isCustomDeparture && firstEta != null)
          ? firstEta.etaTimes.where((t) => !t.isBefore(firstCutoff)).toList(growable: false)
          : const <DateTime>[];
      // Measure countdown from `ctx.now` (including walk time to stop) so a 15-min walk + 9-min wait
      // NEVER displays a contradictory "9 分鐘後有車" (#9).
      final totalWaitFromNowMin =
          (((firstWalk?.durationSec ?? 0) + firstTransit.waitSec) / 60).round();
      if (catchable.isNotEmpty) {
        final minsFromNow =
            (catchable.first.difference(ctx.now).inSeconds / 60).round().clamp(0, 180);
        countdownLabel = minsFromNow <= 1 ? '即將到站' : '$minsFromNow 分鐘後有車';
      } else if (firstTransit.waitSec > 0) {
        countdownLabel =
            totalWaitFromNowMin <= 1 ? '即將開出' : '約 $totalWaitFromNowMin 分鐘後有車';
      }
    }

    final transferSummary = it.transfers == 0 ? '直達' : '轉乘 ${it.transfers} 次';
    final summaryLine = [
      if (firstWalk != null && boardingStopName.trim().isNotEmpty)
        '${(firstWalk.durationSec / 60).round().clamp(1, 120)} 分到${boardingStopName.trim()}'
      else if (boardingStopName.trim().isNotEmpty)
        '於 ${boardingStopName.trim()} 上車',
      if (countdownLabel.isNotEmpty) countdownLabel,
      transferSummary,
    ].join(' · ');

    final legs = <LegViewModel>[];
    var cursor = ctx.departTime;
    var transitIdx = 0;

    for (var i = 0; i < it.legs.length; i++) {
      final leg = it.legs[i];
      if (leg is WalkLeg) {
        final start = cursor;
        final end = start.add(Duration(seconds: leg.durationSec));
        cursor = end;
        final prevLeg = i > 0 ? it.legs[i - 1] : null;
        final nextLeg = i + 1 < it.legs.length ? it.legs[i + 1] : null;
        final transferLabel = (leg.isTransfer || leg.isMtrInterchange)
            ? formatTransferLabel(
                isMtrInterchange: leg.isMtrInterchange,
                isSameStopGroup: leg.isSameStopGroup,
                fromStopId: leg.fromId,
                toStopId: leg.toId,
                walkMeters: leg.distanceMeters,
                fromMode: prevLeg is TransitLeg ? prevLeg.mode : null,
                toMode: nextLeg is TransitLeg ? nextLeg.mode : null,
              )
            : null;
        final isTightWalk =
            leg.isTransfer && nextLeg is TransitLeg && isTightTransferWait(nextLeg.waitSec);
        final elevGainM = leg.walkResult?.elevationGainM.round() ?? 0;
        legs.add(
          LegViewModel(
            isWalk: true,
            color: const Color(0xFF94A3B8),
            foregroundColor: const Color(0xFF64748B),
            startTimeLabel: _hhMm(start),
            endTimeLabel: _hhMm(end),
            arriveStopTimeLabel: _hhMm(start),
            fromStopName: ctx.stopNameZh(leg.fromId, leg.fromLabel),
            toStopName: ctx.stopNameZh(leg.toId, leg.toLabel),
            badgeLabel: '步行',
            directionLabel: '',
            durationLabel: formatWalkSummary(
              leg.durationSec,
              leg.distanceMeters.round(),
              elevationGainM: elevGainM,
            ),
            fareLabel: '',
            transferLabel: transferLabel,
            isTight: isTightWalk,
            walkFacilityTags: _walkTagsFor(leg, ctx.walkPenalties),
            sourceLegIndex: i,
          ),
        );
      } else {
        final tLeg = leg as TransitLeg;
        final tMode = resolveTransitMode(tLeg.operatorCode, tLeg.mode);
        final style = modeStyles[tMode]!;

        // Guarantee a compact transfer row between consecutive transit legs.
        if (i > 0 && it.legs[i - 1] is TransitLeg) {
          final prevLeg = it.legs[i - 1] as TransitLeg;
          final sameId = prevLeg.toStopUid.isNotEmpty && prevLeg.toStopUid == tLeg.fromStopUid;
          final isMtrTransfer = prevLeg.operatorCode.toUpperCase() == 'MTR' &&
              tLeg.operatorCode.toUpperCase() == 'MTR';
          final transferLabel = formatTransferLabel(
            isMtrInterchange: isMtrTransfer,
            isSameStopGroup: sameId,
            fromStopId: prevLeg.toStopUid,
            toStopId: tLeg.fromStopUid,
            walkMeters: 0.0,
            fromMode: prevLeg.mode,
            toMode: tLeg.mode,
          );
          final waitClock = tLeg.boardClock != null
              ? tLeg.boardClock!.subtract(Duration(seconds: tLeg.waitSec))
              : cursor;
          legs.add(
            LegViewModel(
              isWalk: true,
              color: const Color(0xFF94A3B8),
              foregroundColor: const Color(0xFF64748B),
              startTimeLabel: _hhMm(waitClock),
              endTimeLabel: _hhMm(waitClock),
              arriveStopTimeLabel: _hhMm(waitClock),
              fromStopName: ctx.stopNameZh(prevLeg.toStopUid, prevLeg.toStopName),
              toStopName: ctx.stopNameZh(tLeg.fromStopUid, tLeg.fromStopName),
              badgeLabel: transferLabel,
              directionLabel: '',
              // Do not fabricate '1 分' on zero-second same-stop transfer rows (Issue #20).
              durationLabel: isMtrTransfer ? formatLegDuration(tLeg.waitSec) : '',
              fareLabel: '',
              transferLabel: transferLabel,
              isTight: isTightTransferWait(tLeg.waitSec),
              sourceLegIndex: i,
            ),
          );
        }

        final eta = ctx.legEtas[_etaKey(tLeg)];
        // Consume pre-evaluated clocks directly (or cascaded live-ETA clocks when available).
        final DateTime boardClock;
        final DateTime alightClock;
        final DateTime arriveStopClock;
        if (!ctx.isCustomDeparture &&
            eta != null &&
            eta.estBoardTime != null &&
            eta.estArrivalTime != null) {
          arriveStopClock = cursor;
          boardClock = eta.estBoardTime!;
          alightClock = eta.estArrivalTime!;
        } else if (tLeg.boardClock != null && tLeg.alightClock != null) {
          boardClock = tLeg.boardClock!;
          alightClock = tLeg.alightClock!;
          arriveStopClock = boardClock.subtract(Duration(seconds: tLeg.waitSec));
        } else {
          arriveStopClock = cursor;
          boardClock = arriveStopClock.add(Duration(seconds: tLeg.waitSec));
          alightClock = boardClock.add(Duration(seconds: tLeg.inVehicleSec));
        }
        cursor = alightClock;

        // Strictly hide any ETA that arrives before earliest catchable board time (#ETA-Hide).
        final hasPriorLeg = i > 0;
        final cutoff = eta?.earliestBoardTime ??
            (hasPriorLeg
                ? arriveStopClock.add(const Duration(seconds: 30))
                : arriveStopClock);
        final catchableTimes = (!ctx.isCustomDeparture && eta != null)
            ? eta.etaTimes.where((t) => !t.isBefore(cutoff)).toList(growable: false)
            : const <DateTime>[];
        final catchableMins = catchableTimes
            .map((t) => (t.difference(ctx.now).inSeconds / 60).round().clamp(0, 180))
            .take(3)
            .toList(growable: false);

        final DepartureSource depSource;
        final String depLabel;
        if (catchableMins.isNotEmpty) {
          depSource = eta!.isLive ? DepartureSource.live : DepartureSource.timetable;
          depLabel = formatDepartures(catchableMins);
        } else if (it.effectiveTags.contains(ItineraryTag.waitUnknown) ||
            (tLeg.waitSec == 0 && tLeg.headwaySec == null && !tLeg.headwayEstimated)) {
          depSource = DepartureSource.unknown;
          depLabel = '班次未提供';
        } else if (tLeg.headwaySec != null && tLeg.headwaySec! > 0) {
          depSource = style.defaultDepartureSource;
          depLabel = '每 ${(tLeg.headwaySec! / 60).round().clamp(1, 180)} 分鐘一班';
        } else {
          depSource = DepartureSource.unknown;
          depLabel = '班次未提供';
        }

        final isRail = tMode == TransitMode.mtr ||
            tMode == TransitMode.ael ||
            tMode == TransitMode.lrt;
        final rawPlat = eta?.platform?.trim();
        final platformLabel =
            (isRail && rawPlat != null && rawPlat.isNotEmpty) ? '$rawPlat 號月台' : null;
        final stopCount = (tLeg.toSeq - tLeg.fromSeq).abs();
        final legTone = tLeg.isSuspended
            ? ServiceStatusTone.red
            : (tLeg.disruptionWarnings.isNotEmpty || tLeg.disruptionDelaySec > 0
                ? ServiceStatusTone.amber
                : ServiceStatusTone.normal);
        final trueFullFare = tLeg.routeFullFareCents ?? tLeg.adultFareCents;
        final sectionNote = _isSectionFareLeg(tLeg)
            ? formatSectionFareNote(
                legFareCents: tLeg.fareCents,
                fullRouteFareCents: trueFullFare != null &&
                        tLeg.fareCents != null &&
                        trueFullFare > tLeg.fareCents!
                    ? trueFullFare
                    : null,
              )
            : null;
        String? extraSlot =
            style.extraSlotBuilder?.call(tLeg, ctx.selectedFerryVariant);
        if ((extraSlot == null || extraSlot.isEmpty) &&
            tMode == TransitMode.ferry &&
            (tLeg.ferryVariantCode != null || tLeg.ferryFareClass != null)) {
          extraSlot = officialFerryVariantLabel(
            variantCode: tLeg.ferryVariantCode ?? 'ORD',
            fareClass: tLeg.ferryFareClass ?? 'STD',
          );
        }
        if ((tMode == TransitMode.mtr || tMode == TransitMode.ael) &&
            ctx.mtrExitsByStation.isNotEmpty &&
            ctx.resolveCoord != null) {
          final nextLeg = i + 1 < it.legs.length ? it.legs[i + 1] : null;
          if (nextLeg is WalkLeg &&
              !nextLeg.isMtrInterchange &&
              nextLeg.fromId != nextLeg.toId) {
            final stationCode = tLeg.toStopUid.split(':').last.toUpperCase();
            final exits = ctx.mtrExitsByStation[stationCode];
            final stationCoord = ctx.resolveCoord!(tLeg.toStopUid);
            final targetCoord = ctx.resolveCoord!(nextLeg.toId);
            if (exits != null &&
                exits.isNotEmpty &&
                stationCoord != null &&
                targetCoord != null) {
              final rec = recommendMtrExit(
                targetLat: targetCoord.lat,
                targetLon: targetCoord.lon,
                centroidLat: stationCoord.lat,
                centroidLon: stationCoord.lon,
                exits: exits,
              );
              if (!rec.isEstimated &&
                  rec.exitCode != null &&
                  rec.exitCode!.isNotEmpty) {
                final exitChip = '建議 ${rec.exitCode} 出口';
                extraSlot = extraSlot == null || extraSlot.isEmpty
                    ? exitChip
                    : '$extraSlot · $exitChip';
              }
            }
          }
        }

        legs.add(
          LegViewModel(
            isWalk: false,
            mode: tMode,
            pictogram: style.pictogram,
            color: style.colorFor(tLeg.operatorCode, tLeg.routeCode),
            foregroundColor: style.foregroundFor(tLeg.operatorCode, tLeg.routeCode),
            startTimeLabel: _hhMm(boardClock),
            endTimeLabel: _hhMm(alightClock),
            arriveStopTimeLabel: _hhMm(arriveStopClock),
            fromStopName: ctx.stopNameZh(tLeg.fromStopUid, tLeg.fromStopName),
            toStopName: ctx.stopNameZh(tLeg.toStopUid, tLeg.toStopName),
            platformLabel: platformLabel,
            badgeLabel: style.labelFor(tLeg.operatorCode, tLeg.routeCode),
            directionLabel: '往 ${ctx.stopNameZh(tLeg.toStopUid, tLeg.toStopName)}',
            stopCount: stopCount > 0 ? stopCount : 1,
            durationLabel: formatLegDuration(tLeg.inVehicleSec),
            fareLabel: formatTransitLegFareLabel(
              fareKnown: tLeg.fareKnown,
              fareCents: tLeg.fareCents,
              bbiAppliedCents: tLeg.bbiAppliedCents,
            ),
            departureSource: depSource,
            departureLabel: depLabel,
            extraSlotText: extraSlot,
            sectionFareNote: sectionNote,
            isTight: (eta?.isTight ?? false) ||
                (transitIdx > 0 && isTightTransferWait(tLeg.waitSec)),
            statusTone: legTone,
            transitLegIndex: transitIdx,
            sourceLegIndex: i,
          ),
        );
        transitIdx++;
      }
    }

    return ItineraryViewModel(
      totalMinutes: totalMinutes,
      departureClockLabel: _hhMm(ctx.departTime),
      arrivalClockLabel: _hhMm(arrTime),
      fareLabel: fareLabel,
      isFastest: ctx.isFastest,
      isCheapest: ctx.isCheapest,
      hasSectionFare: hasSectionFare,
      hasBbiDiscount: totalBbiCents > 0,
      totalBbiSavedCents: totalBbiCents,
      statusTone: statusTone,
      countdownLabel: countdownLabel,
      boardingStopName: boardingStopName,
      transferCount: it.transfers,
      summaryLine: summaryLine,
      originLabel: ctx.originLabel,
      destinationLabel: ctx.destinationLabel,
      segments: segments,
      legs: legs,
    );
  }
}
