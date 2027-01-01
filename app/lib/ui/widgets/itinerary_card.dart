import 'package:material_ui/material_ui.dart';

import '../../routing/ferry_variant_logic.dart';
import '../itinerary_presenter.dart';
import '../theme/hophk_theme.dart';
import '../timeline_formatters.dart';
import 'operator_badge.dart';

/// Single-source resolved clocks for an itinerary transit leg (PLAN-11).
class LegTimelineClocks {
  const LegTimelineClocks({
    required this.boardClock,
    required this.alightClock,
    required this.effectiveWaitSec,
  });

  final DateTime boardClock;
  final DateTime alightClock;
  final int effectiveWaitSec;
}

/// Resolves board/alight clocks and wait seconds from a single source (PLAN-11).
/// Enforces `boardClock = max(arriveStopClock, catchableEtaClock)` when a live
/// catchable ETA is available, and `alightClock = boardClock + rideSec`.
LegTimelineClocks resolveLegTimelineClocks({
  required DateTime arriveStopClock,
  required DateTime? catchableEtaClock,
  required int fallbackWaitSec,
  required int rideSec,
}) {
  final safeRideSec = rideSec < 0 ? 0 : rideSec;
  final safeFallbackWaitSec = fallbackWaitSec < 0 ? 0 : fallbackWaitSec;
  final DateTime boardClock;
  if (catchableEtaClock != null) {
    boardClock = catchableEtaClock.isAfter(arriveStopClock)
        ? catchableEtaClock
        : arriveStopClock;
  } else {
    boardClock = arriveStopClock.add(Duration(seconds: safeFallbackWaitSec));
  }
  final rawWaitSec = boardClock.difference(arriveStopClock).inSeconds;
  return LegTimelineClocks(
    boardClock: boardClock,
    alightClock: boardClock.add(Duration(seconds: safeRideSec)),
    effectiveWaitSec: rawWaitSec < 0 ? 0 : rawWaitSec,
  );
}

/// Compact leg strip segment for collapsed & expanded itinerary cards (S24-Fix-1c).
///
/// Strict rules:
/// - ZERO arrows (`→`) between segments — horizontal spacing only.
/// - Walk: plain walker icon + compact minutes `3'` (transparent bg, NO box/fill).
/// - Bus / GMB / Tram: official operator color pill `[mode icon] 60X · 25'` (NO operator name text).
/// - MTR: official MTR line color pill `[rail icon] 荃灣綫 · 8'` (NO `港鐵` text).
/// - Ferry: official ferry color pill `[ferry icon] 35'` (NO operator name text).
class ItineraryBarSegment {
  const ItineraryBarSegment({
    required this.durationSec,
    required this.color,
    this.isWalk = false,
    this.isFerry = false,
    this.label,
    this.foregroundColor,
    this.icon,
    this.modePictogram,
  });

  final int durationSec;
  final Color color;
  final bool isWalk;
  final bool isFerry;
  final String? label;
  final Color? foregroundColor;
  final IconData? icon;
  final TransitModePictogram? modePictogram;

  factory ItineraryBarSegment.fromViewModel(ItinerarySegmentViewModel vm) {
    return ItineraryBarSegment(
      durationSec: vm.durationSec,
      color: vm.color,
      foregroundColor: vm.foregroundColor,
      isWalk: vm.isWalk,
      label: vm.label,
      modePictogram: vm.pictogram,
    );
  }
}

/// Timeline node/leg model for expanded itinerary cards (Batch 2A unified anatomy).
class ItineraryTimelineLeg {
  const ItineraryTimelineLeg({
    required this.startTimeLabel,
    required this.endTimeLabel,
    required this.color,
    required this.isWalk,
    required this.badgeLabel,
    required this.fareLabel,
    required this.directionLabel,
    required this.durationLabel,
    required this.fromStopName,
    required this.toStopName,
    this.stopCount,
    this.nextDeparturesLabel,
    this.etaPills = const [],
    this.etaPrefix = '',
    this.platformLabel,
    this.sectionFareNote,
    this.walkHint,
    this.isTight = false,
    this.onTapStops,
    this.onTapWalk,
    this.modeIcon,
    this.modePictogram,
    this.badgeForegroundColor,
    this.statusTone,
    this.transferLabel,
    this.inlineWidget,
    this.arriveStopTimeLabel,
    this.waitDurationLabel,
    this.departureSource,
    this.departureLabel,
    this.extraSlotText,
    this.walkFacilityTags = const [],
  });

  factory ItineraryTimelineLeg.fromViewModel(
    LegViewModel vm, {
    VoidCallback? onTapStops,
    VoidCallback? onTapWalk,
    Widget? inlineWidget,
  }) {
    return ItineraryTimelineLeg(
      startTimeLabel: vm.startTimeLabel,
      endTimeLabel: vm.endTimeLabel,
      arriveStopTimeLabel: vm.arriveStopTimeLabel,
      color: vm.color,
      badgeForegroundColor: vm.foregroundColor,
      isWalk: vm.isWalk,
      badgeLabel: vm.badgeLabel,
      fareLabel: vm.fareLabel,
      directionLabel: vm.directionLabel,
      durationLabel: vm.durationLabel,
      fromStopName: vm.fromStopName,
      toStopName: vm.toStopName,
      stopCount: vm.stopCount,
      platformLabel: vm.platformLabel,
      sectionFareNote: vm.sectionFareNote,
      transferLabel: vm.transferLabel,
      isTight: vm.isTight,
      modePictogram: vm.pictogram,
      statusTone: vm.statusTone,
      departureSource: vm.departureSource,
      departureLabel: vm.departureLabel,
      extraSlotText: vm.extraSlotText,
      walkFacilityTags: vm.walkFacilityTags,
      onTapStops: onTapStops,
      onTapWalk: onTapWalk,
      inlineWidget: inlineWidget,
    );
  }

  final String startTimeLabel;
  final String endTimeLabel;
  final Color color;
  final bool isWalk;
  final String badgeLabel;
  final String fareLabel;
  final String directionLabel;
  final String durationLabel;
  final String fromStopName;
  final String toStopName;
  final int? stopCount;
  final String? nextDeparturesLabel;
  final List<String> etaPills;
  final String etaPrefix;

  /// Optional real live platform label (e.g. `'2 號月台'`); NEVER hardcoded.
  final String? platformLabel;

  final String? sectionFareNote;
  final String? walkHint;
  final bool isTight;
  final VoidCallback? onTapStops;
  final VoidCallback? onTapWalk;
  final IconData? modeIcon;
  final TransitModePictogram? modePictogram;
  final Color? badgeForegroundColor;
  final ServiceStatusTone? statusTone;
  final String? transferLabel;
  final String? arriveStopTimeLabel;
  final String? waitDurationLabel;
  final DepartureSource? departureSource;
  final String? departureLabel;
  final String? extraSlotText;
  final List<WalkFacilityTag> walkFacilityTags;

  /// Optional inline widget (e.g. interactive `ferry_variant_selector` directly inside a ferry leg).
  final Widget? inlineWidget;
}

class _Palette {
  const _Palette({
    required this.isDark,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.border,
    required this.expandedBorder,
    required this.subtleFill,
    required this.accentInk,
    required this.accentTeal,
    required this.accentTealBg,
    required this.cardBg,
    required this.fastestBg,
    required this.fastestFg,
    required this.cheapestBg,
    required this.cheapestFg,
    required this.bbiBg,
    required this.bbiFg,
    required this.amberBg,
    required this.amberFg,
    required this.amberText,
    required this.nextDepText,
    required this.walkLine,
    required this.originDot,
    required this.destDot,
  });

  final bool isDark;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color border;
  final Color expandedBorder;
  final Color subtleFill;
  final Color accentInk;
  final Color accentTeal;
  final Color accentTealBg;
  final Color cardBg;
  final Color fastestBg;
  final Color fastestFg;
  final Color cheapestBg;
  final Color cheapestFg;
  final Color bbiBg;
  final Color bbiFg;
  final Color amberBg;
  final Color amberFg;
  final Color amberText;
  final Color nextDepText;
  final Color walkLine;
  final Color originDot;
  final Color destDot;

  static _Palette of(BuildContext context) {
    final c = HopHkColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    if (isDark) {
      return _Palette(
        isDark: true,
        textPrimary: c.textPrimary,
        textSecondary: c.textSecondary,
        textMuted: c.textMuted,
        border: c.cardBorder,
        expandedBorder: c.accentTeal,
        subtleFill: c.etaStaleBg,
        accentInk: c.accentTeal,
        accentTeal: c.accentTeal,
        accentTealBg: c.accentTeal.withValues(alpha: 0.16),
        cardBg: c.cardSurface,
        fastestBg: c.etaLiveBg,
        fastestFg: c.etaLiveFg,
        cheapestBg: const Color(0xFF1E3A8A),
        cheapestFg: const Color(0xFFBFDBFE),
        bbiBg: c.etaLiveBg,
        bbiFg: c.etaLiveFg,
        amberBg: c.etaSchedBg,
        amberFg: c.etaSchedFg,
        amberText: c.etaSchedFg,
        nextDepText: c.etaLiveFg,
        walkLine: c.textMuted,
        originDot: c.accentTeal,
        destDot: c.dangerFg,
      );
    }
    return _Palette(
      isDark: false,
      textPrimary: c.textPrimary,
      textSecondary: c.textSecondary,
      textMuted: c.textMuted,
      border: c.cardBorder,
      expandedBorder: c.accentTeal,
      subtleFill: c.etaStaleBg,
      accentInk: HopHkTheme.primaryInk,
      accentTeal: c.accentTeal,
      accentTealBg: c.accentTeal.withValues(alpha: 0.12),
      cardBg: c.cardSurface,
      fastestBg: c.etaLiveBg,
      fastestFg: c.etaLiveFg,
      cheapestBg: const Color(0xFFEFF6FF),
      cheapestFg: const Color(0xFF1E40AF),
      bbiBg: c.etaLiveBg,
      bbiFg: c.etaLiveFg,
      amberBg: c.etaSchedBg,
      amberFg: c.etaSchedFg,
      amberText: c.etaSchedFg,
      nextDepText: c.etaLiveFg,
      walkLine: c.textMuted,
      originDot: c.accentTeal,
      destDot: const Color(0xFFDC2626),
    );
  }
}

/// Compact Collapse / Expand Itinerary Card (S24-Fix-1c).
class ItineraryCard extends StatelessWidget {
  const ItineraryCard({
    super.key,
    required this.totalMinutes,
    required this.arrivalClockLabel,
    required this.fareLabel,
    required this.segments,
    required this.statusTone,
    required this.countdownLabel,
    required this.boardingStopName,
    required this.transferCount,
    required this.expanded,
    required this.onToggleExpanded,
    this.isFastest = false,
    this.isCheapest = false,
    this.hasSectionFare = false,
    this.hasBbiDiscount = false,
    this.departureClockLabel,
    this.originLabel,
    this.destinationLabel,
    this.summaryLineOverride,
    this.timelineLegs = const [],
    this.onRefreshEta,
    this.onSetAlightingReminder,
    this.onSetLeaveByReminder,
    this.alightingButtonKey = const Key('itinerary_alighting_reminder_button'),
    this.leaveByButtonKey = const Key('itinerary_leave_by_reminder_button'),
    this.extraExpandedChildren = const [],
    this.ferryVariants = const [],
    this.selectedFerryVariantId,
    this.onSelectFerryVariant,
  });

  factory ItineraryCard.fromViewModel({
    Key? key,
    required ItineraryViewModel viewModel,
    required bool expanded,
    required VoidCallback onToggleExpanded,
    VoidCallback? Function(LegViewModel leg)? legTapStopsBuilder,
    VoidCallback? Function(LegViewModel leg)? legTapWalkBuilder,
    Widget? Function(LegViewModel leg)? legInlineWidgetBuilder,
    VoidCallback? onRefreshEta,
    VoidCallback? onSetAlightingReminder,
    VoidCallback? onSetLeaveByReminder,
    Key alightingButtonKey = const Key('itinerary_alighting_reminder_button'),
    Key leaveByButtonKey = const Key('itinerary_leave_by_reminder_button'),
    List<Widget> extraExpandedChildren = const [],
    List<FerryVariantOption> ferryVariants = const [],
    String? selectedFerryVariantId,
    ValueChanged<FerryVariantOption>? onSelectFerryVariant,
  }) {
    return ItineraryCard(
      key: key,
      totalMinutes: viewModel.totalMinutes,
      arrivalClockLabel: viewModel.arrivalClockLabel,
      departureClockLabel: viewModel.departureClockLabel,
      originLabel: viewModel.originLabel,
      destinationLabel: viewModel.destinationLabel,
      summaryLineOverride: viewModel.summaryLine,
      fareLabel: viewModel.fareLabel,
      isFastest: viewModel.isFastest,
      isCheapest: viewModel.isCheapest,
      hasSectionFare: viewModel.hasSectionFare,
      hasBbiDiscount: viewModel.hasBbiDiscount,
      segments: [
        for (final s in viewModel.segments) ItineraryBarSegment.fromViewModel(s),
      ],
      statusTone: viewModel.statusTone,
      countdownLabel: viewModel.countdownLabel,
      boardingStopName: viewModel.boardingStopName,
      transferCount: viewModel.transferCount,
      expanded: expanded,
      onToggleExpanded: onToggleExpanded,
      timelineLegs: [
        for (final l in viewModel.legs)
          ItineraryTimelineLeg.fromViewModel(
            l,
            onTapStops: legTapStopsBuilder?.call(l),
            onTapWalk: legTapWalkBuilder?.call(l),
            inlineWidget: legInlineWidgetBuilder?.call(l),
          ),
      ],
      onRefreshEta: onRefreshEta,
      onSetAlightingReminder: onSetAlightingReminder,
      onSetLeaveByReminder: onSetLeaveByReminder,
      alightingButtonKey: alightingButtonKey,
      leaveByButtonKey: leaveByButtonKey,
      extraExpandedChildren: extraExpandedChildren,
      ferryVariants: ferryVariants,
      selectedFerryVariantId: selectedFerryVariantId,
      onSelectFerryVariant: onSelectFerryVariant,
    );
  }

  final int totalMinutes;
  final String arrivalClockLabel;
  final String fareLabel;
  final List<ItineraryBarSegment> segments;
  final ServiceStatusTone statusTone;
  final String countdownLabel;
  final String boardingStopName;
  final int transferCount;
  final bool expanded;
  final VoidCallback onToggleExpanded;
  final bool isFastest;
  final bool isCheapest;
  final bool hasSectionFare;
  final bool hasBbiDiscount;
  final String? departureClockLabel;
  final String? originLabel;
  final String? destinationLabel;

  /// Optional 1-line summary override (e.g. `3 分鐘到河旺街 · 3 分鐘後有車 · 轉乘 1 次`).
  final String? summaryLineOverride;

  final List<ItineraryTimelineLeg> timelineLegs;
  final VoidCallback? onRefreshEta;
  final VoidCallback? onSetAlightingReminder;
  final VoidCallback? onSetLeaveByReminder;
  final Key alightingButtonKey;
  final Key leaveByButtonKey;
  final List<Widget> extraExpandedChildren;
  final List<FerryVariantOption> ferryVariants;
  final String? selectedFerryVariantId;
  final ValueChanged<FerryVariantOption>? onSelectFerryVariant;

  @override
  Widget build(BuildContext context) {
    final p = _Palette.of(context);
    final transferText = transferCount == 0 ? '直達' : '轉乘 $transferCount 次';
    final cleanBoarding = boardingStopName.trim();
    final String summaryText;
    if (summaryLineOverride != null && summaryLineOverride!.trim().isNotEmpty) {
      summaryText = summaryLineOverride!.trim();
    } else {
      final parts = <String>[
        if (cleanBoarding.isNotEmpty) '於 $cleanBoarding 上車',
        if (countdownLabel.trim().isNotEmpty) countdownLabel.trim(),
        transferText,
      ];
      summaryText = parts.join(' · ');
    }

    final finalDest = (destinationLabel != null &&
            destinationLabel!.trim().isNotEmpty)
        ? destinationLabel!.trim()
        : (timelineLegs.isNotEmpty ? timelineLegs.last.toStopName.trim() : '');

    // Check whether a ferry leg already embeds an inline selector so we don't duplicate it.
    final hasInlineFerryWidget =
        expanded && timelineLegs.any((l) => l.inlineWidget != null);

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      color: p.cardBg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: expanded ? p.expandedBorder : p.border,
          width: expanded ? 1.5 : 1.0,
        ),
      ),
      child: InkWell(
        onTap: onToggleExpanded,
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Row 1: bold `X 分鐘 · HH:MM 到達` (left) | bold fare + chevron `⌄`/`⌃` (right)
              Builder(
                builder: (ctx) {
                  final durationAndBadges = Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '$totalMinutes 分鐘 · $arrivalClockLabel 到達',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w800,
                          color: p.textPrimary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      if (isFastest)
                        _TagPill(
                          label: '最快',
                          bg: p.fastestBg,
                          fg: p.fastestFg,
                        ),
                      if (isCheapest)
                        _TagPill(
                          label: '最平',
                          bg: p.cheapestBg,
                          fg: p.cheapestFg,
                        ),
                    ],
                  );
                  final fareAndChevron = Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              fareLabel,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w800,
                                color: p.textPrimary,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 2),
                          Icon(
                            expanded
                                ? Icons.keyboard_arrow_up_rounded
                                : Icons.keyboard_arrow_down_rounded,
                            size: 20,
                            color: p.textSecondary,
                          ),
                        ],
                      ),
                      if (hasBbiDiscount || hasSectionFare) ...[
                        const SizedBox(height: 2),
                        Wrap(
                          alignment: WrapAlignment.end,
                          spacing: 4,
                          runSpacing: 2,
                          children: [
                            if (hasBbiDiscount)
                              _TagPill(
                                label: '轉乘優惠',
                                bg: p.bbiBg,
                                fg: p.bbiFg,
                              ),
                            if (hasSectionFare)
                              _TagPill(
                                label: '分段',
                                bg: p.amberBg,
                                fg: p.amberFg,
                              ),
                          ],
                        ),
                      ],
                    ],
                  );
                  if (HopHkTheme.isLargeText(ctx)) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        durationAndBadges,
                        const SizedBox(height: 4),
                        Align(
                          alignment: Alignment.centerRight,
                          child: fareAndChevron,
                        ),
                      ],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(child: durationAndBadges),
                      const SizedBox(width: 6),
                      fareAndChevron,
                    ],
                  );
                },
              ),
              const SizedBox(height: 9),
              // Row 2: Compact Leg Strip (ZERO arrows)
              _CompactLegStrip(
                key: const Key('itinerary_proportional_bar'),
                segments: segments,
                palette: p,
              ),
              if (ferryVariants.isNotEmpty && !hasInlineFerryWidget) ...[
                const SizedBox(height: 8),
                Wrap(
                  key: const Key('ferry_variant_selector'),
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final v in ferryVariants)
                      _buildFerryVariantPill(v, p),
                  ],
                ),
              ],
              const SizedBox(height: 8),
              // Row 3: 1-line glanceable summary
              Row(
                key: const Key('itinerary_boarding_line'),
                children: [
                  Icon(
                    Icons.directions_walk_rounded,
                    size: 14,
                    color: p.textMuted,
                  ),
                  const SizedBox(width: 3),
                  Expanded(
                    child: Text(
                      summaryText,
                      maxLines: HopHkTheme.isLargeText(context) ? null : 1,
                      overflow: HopHkTheme.isLargeText(context)
                          ? null
                          : TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: p.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
              if (expanded) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 11),
                  child: Divider(height: 1, color: p.border),
                ),
                // Expanded vertical timeline.
                if (timelineLegs.isNotEmpty &&
                    timelineLegs.first.isWalk &&
                    (originLabel?.trim().isNotEmpty == true ||
                        timelineLegs.first.fromStopName.trim().isNotEmpty))
                  _TimelineOriginRow(
                    timeLabel: timelineLegs.first.startTimeLabel,
                    originName: (originLabel?.trim().isNotEmpty == true)
                        ? originLabel!.trim()
                        : timelineLegs.first.fromStopName.trim(),
                    palette: p,
                  ),
                for (var i = 0; i < timelineLegs.length; i++)
                  _TimelineLegRow(
                    leg: timelineLegs[i],
                    legIndex: i,
                    palette: p,
                  ),
                if (finalDest.isNotEmpty)
                  _TimelineFinalRow(
                    arrivalClockLabel: arrivalClockLabel,
                    destinationLabel: finalDest,
                    palette: p,
                  ),
                if (onRefreshEta != null ||
                    onSetAlightingReminder != null ||
                    onSetLeaveByReminder != null) ...[
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      if (onRefreshEta != null)
                        TextButton.icon(
                          key: const Key('itinerary_refresh_eta_button'),
                          onPressed: onRefreshEta,
                          icon: const Icon(Icons.refresh_rounded, size: 15),
                          label: const Text(
                            '更新',
                            style: TextStyle(fontSize: 12),
                          ),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                        ),
                      if (onSetAlightingReminder != null)
                        OutlinedButton.icon(
                          key: alightingButtonKey,
                          onPressed: onSetAlightingReminder,
                          icon: const Icon(
                            Icons.notifications_active_outlined,
                            size: 15,
                          ),
                          label: const Text(
                            '落車',
                            style: TextStyle(fontSize: 12),
                          ),
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            side: BorderSide(color: p.border),
                          ),
                        ),
                      if (onSetLeaveByReminder != null)
                        OutlinedButton.icon(
                          key: leaveByButtonKey,
                          onPressed: onSetLeaveByReminder,
                          icon: const Icon(Icons.schedule_outlined, size: 15),
                          label: const Text(
                            '出門',
                            style: TextStyle(fontSize: 12),
                          ),
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            side: BorderSide(color: p.border),
                          ),
                        ),
                    ],
                  ),
                ],
                ...extraExpandedChildren,
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFerryVariantPill(FerryVariantOption v, _Palette p) {
    final selected = v.id == selectedFerryVariantId ||
        (selectedFerryVariantId == null && v == ferryVariants.first);
    return ChoiceChip(
      key: Key('ferry_variant_pill_${v.id}'),
      showCheckmark: false,
      label: Text(
        v.pillLabel,
        style: TextStyle(
          fontSize: 12,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          color: selected
              ? (p.isDark ? const Color(0xFFCCFBF1) : HopHkTheme.primaryInk)
              : p.textSecondary,
        ),
      ),
      selected: selected,
      backgroundColor: p.subtleFill,
      selectedColor: p.accentTealBg,
      side: BorderSide(
        color: selected ? p.accentTeal : p.border,
        width: 1,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      labelPadding: const EdgeInsets.symmetric(horizontal: 2),
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      onSelected: onSelectFerryVariant == null
          ? null
          : (s) {
              if (s) onSelectFerryVariant!(v);
            },
    );
  }
}

class _CompactLegStrip extends StatelessWidget {
  const _CompactLegStrip({
    super.key,
    required this.segments,
    required this.palette,
  });

  final List<ItineraryBarSegment> segments;
  final _Palette palette;

  @override
  Widget build(BuildContext context) {
    if (segments.isEmpty) return const SizedBox.shrink();
    return Wrap(
      spacing: 7,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final seg in segments)
          if (seg.isWalk)
            Container(
              color: Colors.transparent,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.directions_walk_rounded,
                    size: 16,
                    color: palette.textMuted,
                  ),
                  const SizedBox(width: 1),
                  Text(
                    formatLegDuration(seg.durationSec),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: palette.textSecondary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            )
          else
            _buildTransitPill(seg),
      ],
    );
  }

  Widget _buildTransitPill(ItineraryBarSegment seg) {
    final durLabel = formatLegDuration(seg.durationSec);
    final fg = seg.foregroundColor ?? Colors.white;
    final cleanLabel = seg.label?.trim() ?? '';
    final String pillText = cleanLabel.isNotEmpty ? '$cleanLabel · $durLabel' : durLabel;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: seg.color,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (seg.modePictogram != null)
            TransitModeIcon(
              mode: seg.modePictogram!,
              color: fg,
              size: 13,
            )
          else
            Icon(
              seg.icon ?? Icons.directions_bus_rounded,
              size: 13,
              color: fg,
            ),
          const SizedBox(width: 4),
          Text(
            pillText,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w800,
              color: fg,
              height: 1.1,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _TimelineOriginRow extends StatelessWidget {
  const _TimelineOriginRow({
    required this.timeLabel,
    required this.originName,
    required this.palette,
  });

  final String timeLabel;
  final String originName;
  final _Palette palette;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        SizedBox(
          width: 46,
          child: Align(
            alignment: Alignment.centerRight,
            child: Text(
              timeLabel,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: palette.textSecondary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
        const SizedBox(width: 10),
        SizedBox(
          width: 16,
          child: Center(
            child: Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                color: palette.cardBg,
                shape: BoxShape.circle,
                border: Border.all(color: palette.originDot, width: 2.5),
              ),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            originName,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: palette.textPrimary,
            ),
          ),
        ),
      ],
    );
  }
}

class _DottedVerticalLine extends StatelessWidget {
  const _DottedVerticalLine({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: const Size(2, 24),
      painter: _DottedLinePainter(color: color),
    );
  }
}

class _DottedLinePainter extends CustomPainter {
  const _DottedLinePainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    final x = size.width / 2;
    const dash = 3.0;
    const gap = 3.5;
    var y = 0.0;
    while (y < size.height) {
      final endY = (y + dash).clamp(0.0, size.height);
      canvas.drawLine(Offset(x, y), Offset(x, endY), paint);
      y += dash + gap;
    }
  }

  @override
  bool shouldRepaint(covariant _DottedLinePainter oldDelegate) =>
      oldDelegate.color != color;
}

class _TimelineLegRow extends StatelessWidget {
  const _TimelineLegRow({
    required this.leg,
    required this.legIndex,
    required this.palette,
  });

  final ItineraryTimelineLeg leg;
  final int legIndex;
  final _Palette palette;

  @override
  Widget build(BuildContext context) {
    return leg.isWalk ? _buildWalkRow(context) : _buildTransitRow(context);
  }

  Widget _buildWalkRow(BuildContext context) {
    final p = palette;
    final transferText = (leg.transferLabel != null &&
            leg.transferLabel!.trim().isNotEmpty)
        ? leg.transferLabel!.trim()
        : '';
    final hintParts = <String>[
      if (leg.durationLabel.trim().isNotEmpty) leg.durationLabel.trim(),
      if (transferText.isNotEmpty && !leg.durationLabel.contains(transferText))
        transferText,
      if (leg.walkHint != null &&
          leg.walkHint!.trim().isNotEmpty &&
          !leg.durationLabel.contains(leg.walkHint!.trim()))
        leg.walkHint!.trim(),
    ];
    final labelText = hintParts.join(' · ');
    final isTransferWalk = transferText.isNotEmpty;

    final inner = Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: 46,
              child: isTransferWalk
                  ? Align(
                      alignment: Alignment.centerRight,
                      child: Text(
                        leg.startTimeLabel,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: p.textSecondary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: 16,
              child: isTransferWalk
                  ? Column(
                      children: [
                        Container(
                          width: 9,
                          height: 9,
                          decoration: BoxDecoration(
                            color: p.cardBg,
                            shape: BoxShape.circle,
                            border: Border.all(color: p.walkLine, width: 2),
                          ),
                        ),
                        Expanded(
                          child: _DottedVerticalLine(color: p.walkLine),
                        ),
                      ],
                    )
                  : Center(
                      child: _DottedVerticalLine(color: p.walkLine),
                    ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.directions_walk_rounded,
                          size: 14,
                          color: p.textMuted,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            labelText,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: p.textSecondary,
                            ),
                          ),
                        ),
                        if (leg.walkFacilityTags.isNotEmpty) ...[
                          const SizedBox(width: 4),
                          for (final tag in leg.walkFacilityTags)
                            Padding(
                              padding: const EdgeInsets.only(right: 4),
                              child: Tooltip(
                                message: tag.label,
                                child: Semantics(
                                  label: tag.label,
                                  child: Icon(
                                    tag.icon,
                                    size: 14,
                                    color: p.textMuted,
                                  ),
                                ),
                              ),
                            ),
                        ],
                        if (leg.onTapWalk != null) ...[
                          const SizedBox(width: 2),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 16,
                            color: p.textMuted,
                          ),
                        ],
                      ],
                    ),
                    if (leg.isTight) ...[
                      const SizedBox(height: 3),
                      Container(
                        key: const Key('timeline_tight_badge'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: p.amberBg,
                          borderRadius: BorderRadius.circular(5),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.warning_amber_rounded,
                              size: 12,
                              color: p.amberFg,
                            ),
                            const SizedBox(width: 2),
                            Text(
                              '緊迫',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: p.amberFg,
                                height: 1.1,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );

    if (leg.onTapWalk != null) {
      return InkWell(
        key: Key('timeline_walk_leg_$legIndex'),
        borderRadius: BorderRadius.circular(8),
        onTap: leg.onTapWalk,
        child: inner,
      );
    }
    return inner;
  }

  Widget _buildTransitRow(BuildContext context) {
    final p = palette;
    final badgeFg = leg.badgeForegroundColor ?? Colors.white;
    final icon = leg.modeIcon ?? Icons.directions_bus_rounded;
    final cleanPlatform = leg.platformLabel?.trim() ?? '';

    final arriveClock = (leg.arriveStopTimeLabel != null &&
            leg.arriveStopTimeLabel!.trim().isNotEmpty)
        ? leg.arriveStopTimeLabel!.trim()
        : leg.startTimeLabel;
    final waitSemantic = (leg.waitDurationLabel != null &&
            leg.waitDurationLabel!.trim().isNotEmpty)
        ? leg.waitDurationLabel!.trim()
        : '';
    final semanticParts = <String>[
      if (arriveClock.isNotEmpty) '$arriveClock 到達 ${leg.fromStopName}',
      if (waitSemantic.isNotEmpty) waitSemantic,
      '${leg.startTimeLabel} 乘搭 ${leg.badgeLabel} ${leg.directionLabel}',
      if (leg.endTimeLabel.isNotEmpty)
        '${leg.endTimeLabel} 於 ${leg.toStopName} 下車',
    ];

    return Semantics(
      label: semanticParts.join('，'),
      child: Padding(
        padding: const EdgeInsets.only(top: 2, bottom: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Top node: arrive-boarding-stop HH:mm + boarding stop name on spine
            Row(
              key: Key('timeline_board_node_$legIndex'),
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                SizedBox(
                  width: 46,
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: Text(
                      arriveClock,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: p.textPrimary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                SizedBox(
                  width: 16,
                  height: 16,
                  child: Center(
                    child: Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        color: leg.color,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    cleanPlatform.isNotEmpty
                        ? '${leg.fromStopName}（$cleanPlatform）'
                        : leg.fromStopName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: p.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SizedBox(width: 46),
                  const SizedBox(width: 10),
                  SizedBox(
                    width: 16,
                    child: Center(
                      child: Container(
                        width: 3.5,
                        decoration: BoxDecoration(
                          color: leg.color,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  // Right column: unified 4-row anatomy for all 7 transit modes
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // Row 2: [pictogram route] 往 方向  N 站 · M 分 ›  [⚠ 緊迫]  $X.X
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                child: Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    InkWell(
                                      key: Key('timeline_route_badge_$legIndex'),
                                      borderRadius: BorderRadius.circular(7),
                                      onTap: leg.onTapStops,
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 7,
                                          vertical: 3,
                                        ),
                                        decoration: BoxDecoration(
                                          color: leg.color,
                                          borderRadius: BorderRadius.circular(7),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            if (leg.modePictogram != null)
                                              TransitModeIcon(
                                                mode: leg.modePictogram!,
                                                color: badgeFg,
                                                size: 13,
                                              )
                                            else
                                              Icon(icon, size: 13, color: badgeFg),
                                            const SizedBox(width: 4),
                                            Text(
                                              leg.badgeLabel,
                                              style: TextStyle(
                                                fontSize: 12,
                                                fontWeight: FontWeight.w800,
                                                color: badgeFg,
                                                height: 1.1,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    Text(
                                      leg.directionLabel,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                        color: p.textPrimary,
                                      ),
                                    ),
                                    if (leg.stopCount != null ||
                                        leg.durationLabel.trim().isNotEmpty)
                                      InkWell(
                                        onTap: leg.onTapStops,
                                        child: Text(
                                          '${[
                                            if (leg.stopCount != null)
                                              '${leg.stopCount} 站',
                                            if (leg.durationLabel.trim().isNotEmpty)
                                              leg.durationLabel.trim(),
                                          ].join(' · ')} ›',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: p.accentInk,
                                          ),
                                        ),
                                      ),
                                    if (leg.isTight)
                                      Container(
                                        key: const Key('timeline_tight_badge'),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: p.amberBg,
                                          borderRadius: BorderRadius.circular(5),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(
                                              Icons.warning_amber_rounded,
                                              size: 12,
                                              color: p.amberFg,
                                            ),
                                            const SizedBox(width: 2),
                                            Text(
                                              '緊迫',
                                              style: TextStyle(
                                                fontSize: 10.5,
                                                fontWeight: FontWeight.w700,
                                                color: p.amberFg,
                                                height: 1.1,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              if (leg.fareLabel.isNotEmpty) ...[
                                const SizedBox(width: 8),
                                Text(
                                  leg.fareLabel,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    color: p.textPrimary,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                          // Row 3: [sensors|schedule icon] departureLabel
                          if (leg.departureLabel != null &&
                              leg.departureLabel!.trim().isNotEmpty) ...[
                            const SizedBox(height: 5),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  leg.departureSource == DepartureSource.live
                                      ? Icons.sensors_rounded
                                      : Icons.schedule_rounded,
                                  size: 13,
                                  color: leg.departureSource ==
                                          DepartureSource.live
                                      ? p.accentTeal
                                      : p.textMuted,
                                ),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    leg.departureLabel!.trim(),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                      color: leg.departureSource ==
                                              DepartureSource.live
                                          ? (p.isDark
                                              ? const Color(0xFFCCFBF1)
                                              : HopHkTheme.primaryInk)
                                          : p.nextDepText,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ] else if (leg.etaPills.isNotEmpty) ...[
                            const SizedBox(height: 5),
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Icon(
                                  Icons.sensors_rounded,
                                  size: 13,
                                  color: p.accentTeal,
                                ),
                                for (var idx = 0; idx < leg.etaPills.length; idx++)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 7,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: idx == 0
                                          ? p.accentTealBg
                                          : p.subtleFill,
                                      borderRadius: BorderRadius.circular(6),
                                      border: Border.all(
                                        color: idx == 0 ? p.accentTeal : p.border,
                                        width: 0.8,
                                      ),
                                    ),
                                    child: Text(
                                      leg.etaPills[idx],
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: idx == 0
                                            ? (p.isDark
                                                ? const Color(0xFFCCFBF1)
                                                : HopHkTheme.primaryInk)
                                            : p.textPrimary,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ] else if (leg.nextDeparturesLabel != null) ...[
                            const SizedBox(height: 4),
                            Text(
                              leg.nextDeparturesLabel!,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: p.nextDepText,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ],
                          if (leg.extraSlotText != null &&
                              leg.extraSlotText!.trim().isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              leg.extraSlotText!.trim(),
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w500,
                                color: p.textSecondary,
                              ),
                            ),
                          ],
                          if (leg.inlineWidget != null) ...[
                            const SizedBox(height: 6),
                            leg.inlineWidget!,
                          ],
                  if (leg.sectionFareNote != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      leg.sectionFareNote!,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: p.amberText,
                      ),
                    ),
                  ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // Bottom node: alight HH:mm + alighting stop name on spine
            if (leg.endTimeLabel.trim().isNotEmpty &&
                leg.toStopName.trim().isNotEmpty)
              Row(
                key: Key('timeline_alight_node_$legIndex'),
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  SizedBox(
                    width: 46,
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: Text(
                        leg.endTimeLabel,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: p.textPrimary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: Center(
                      child: Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          color: p.cardBg,
                          shape: BoxShape.circle,
                          border: Border.all(color: leg.color, width: 2.5),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      leg.toStopName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: p.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

class _TimelineFinalRow extends StatelessWidget {
  const _TimelineFinalRow({
    required this.arrivalClockLabel,
    required this.destinationLabel,
    required this.palette,
  });

  final String arrivalClockLabel;
  final String destinationLabel;
  final _Palette palette;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return Padding(
      key: const Key('timeline_final_destination_row'),
      padding: const EdgeInsets.only(top: 2, bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 46,
            child: Align(
              alignment: Alignment.centerRight,
              child: Text(
                arrivalClockLabel,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  color: p.textPrimary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          SizedBox(
            width: 16,
            child: Center(
              child: Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: p.destDot,
                  shape: BoxShape.circle,
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              destinationLabel,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w800,
                color: p.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TagPill extends StatelessWidget {
  const _TagPill({
    super.key,
    required this.label,
    required this.bg,
    required this.fg,
  });

  final String label;
  final Color bg;
  final Color fg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: fg,
        ),
      ),
    );
  }
}
