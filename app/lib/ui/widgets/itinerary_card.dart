import 'package:material_ui/material_ui.dart';

import '../../routing/ferry_variant_logic.dart';
import '../theme/hophk_theme.dart';

/// Proportional color bar segment for collapsed itinerary cards.
class ItineraryBarSegment {
  const ItineraryBarSegment({
    required this.durationSec,
    required this.color,
    this.isWalk = false,
  });

  final int durationSec;
  final Color color;
  final bool isWalk;
}

/// Timeline node/leg model for expanded itinerary cards.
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
    this.sectionFareNote,
    this.walkHint,
    this.isTight = false,
    this.onTapStops,
    this.onTapWalk,
  });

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
  final String? sectionFareNote;
  final String? walkHint;
  final bool isTight;
  final VoidCallback? onTapStops;
  final VoidCallback? onTapWalk;
}

/// Reusable UI Stage 2 Itinerary Card (collapsed summary + expanded timeline).
///
/// Locked rules by Doll:
/// - Collapsed card: bold total mins + `最快`/`最平` badges, top-right arrival
///   clock time (`22:17 到`) + fare (`分段` pill when applicable), proportional
///   horizontal color bar (official HK operator & MTR line colors + walk icons),
///   and boarding line (`ServiceStatusIndicator` + countdown + boarding stop +
///   `轉 N 次`) **omitting redundant route number/line name next to status dot**.
/// - Expanded card: `出發 → 預計到達` pill + `更新即時班次` + `落車提醒` /
///   `出門提醒`, vertical timeline with per-node clock timestamps, official
///   colors, per-leg fare, tappable `N 站 ›`, section-fare note, and
///   `下個班次 X · Y · Z 分鐘`.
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
    this.departureClockLabel,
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
  final String? departureClockLabel;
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
    final transferText = transferCount == 0 ? '直達' : '轉 $transferCount 次';

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        onTap: onToggleExpanded,
        borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Row 1: total mins + badges (left) | arrival time + fare (right)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          '$totalMinutes 分鐘',
                          style: const TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w800,
                            color: HopHkTheme.textPrimary,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                        if (isFastest)
                          const _TagPill(
                            label: '最快',
                            bg: Color(0xFFE6F4EA),
                            fg: Color(0xFF137333),
                          ),
                        if (isCheapest)
                          const _TagPill(
                            label: '最平',
                            bg: Color(0xFFEFF6FF),
                            fg: Color(0xFF1E40AF),
                          ),
                      ],
                    ),
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        '$arrivalClockLabel 到',
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: HopHkTheme.textPrimary,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(height: 2),
                      Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 4,
                        runSpacing: 2,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (hasSectionFare)
                            const _TagPill(
                              label: '分段',
                              bg: Color(0xFFFEF3C7),
                              fg: Color(0xFF92400E),
                            ),
                          Text(
                            fareLabel,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: HopHkTheme.textSecondary,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 10),
              // Row 2: Proportional horizontal color bar (official colors + walk icons)
              _ProportionalColorBar(
                key: const Key('itinerary_proportional_bar'),
                segments: segments,
              ),
              if (ferryVariants.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  key: const Key('ferry_variant_selector'),
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final v in ferryVariants)
                      ChoiceChip(
                        key: Key('ferry_variant_pill_${v.id}'),
                        label: Text(
                          v.pillLabel,
                          style: const TextStyle(fontSize: 12),
                        ),
                        selected: v.id == selectedFerryVariantId ||
                            (selectedFerryVariantId == null &&
                                v == ferryVariants.first),
                        onSelected: onSelectFerryVariant == null
                            ? null
                            : (selected) {
                                if (selected) onSelectFerryVariant!(v);
                              },
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 8),
              // Row 3: Status dot + countdown + boarding stop + transfer count
              // (NO redundant route number/line name next to status dot).
              Row(
                key: const Key('itinerary_boarding_line'),
                children: [
                  ServiceStatusIndicator(tone: statusTone),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '$countdownLabel · ${boardingStopName}上車',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: HopHkTheme.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    transferText,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: HopHkTheme.textSecondary,
                    ),
                  ),
                ],
              ),
              if (expanded) ...[
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Divider(height: 1, color: HopHkTheme.cardBorder),
                ),
                // Expanded header pill + quick action buttons.
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (departureClockLabel != null)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF1F5F9),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Text(
                          '$departureClockLabel 出發 → 預計 $arrivalClockLabel 到達',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: HopHkTheme.textPrimary,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    if (onRefreshEta != null)
                      TextButton.icon(
                        key: const Key('itinerary_refresh_eta_button'),
                        onPressed: onRefreshEta,
                        icon: const Icon(Icons.refresh_rounded, size: 16),
                        label: const Text('更新即時班次'),
                      ),
                    if (onSetAlightingReminder != null)
                      OutlinedButton.icon(
                        key: alightingButtonKey,
                        onPressed: onSetAlightingReminder,
                        icon: const Icon(
                          Icons.notifications_active_outlined,
                          size: 16,
                        ),
                        label: const Text('落車提醒'),
                      ),
                    if (onSetLeaveByReminder != null)
                      OutlinedButton.icon(
                        key: leaveByButtonKey,
                        onPressed: onSetLeaveByReminder,
                        icon: const Icon(Icons.schedule_outlined, size: 16),
                        label: const Text('出門提醒'),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                // Vertical timeline.
                for (var i = 0; i < timelineLegs.length; i++)
                  _TimelineLegRow(leg: timelineLegs[i], legIndex: i),
                ...extraExpandedChildren,
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _ProportionalColorBar extends StatelessWidget {
  const _ProportionalColorBar({super.key, required this.segments});

  final List<ItineraryBarSegment> segments;

  @override
  Widget build(BuildContext context) {
    if (segments.isEmpty) return const SizedBox.shrink();
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: SizedBox(
        height: 12,
        child: Row(
          children: [
            for (var i = 0; i < segments.length; i++) ...[
              if (i > 0) const SizedBox(width: 2),
              Expanded(
                flex: segments[i].durationSec < 60
                    ? 1
                    : (segments[i].durationSec / 60).round().clamp(1, 120),
                child: Container(
                  color: segments[i].isWalk
                      ? const Color(0xFFCBD5E1)
                      : segments[i].color,
                  alignment: Alignment.center,
                  child: segments[i].isWalk
                      ? const FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Icon(
                            Icons.directions_walk,
                            size: 10,
                            color: Color(0xFF334155),
                          ),
                        )
                      : null,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _TimelineLegRow extends StatelessWidget {
  const _TimelineLegRow({
    required this.leg,
    required this.legIndex,
  });

  final ItineraryTimelineLeg leg;
  final int legIndex;

  @override
  Widget build(BuildContext context) {
    final lineColor = leg.isWalk ? const Color(0xFF94A3B8) : leg.color;
    final rowContent = Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Left column: exact clock timestamps.
            SizedBox(
              width: 56,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    leg.startTimeLabel,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: HopHkTheme.textPrimary,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                  Text(
                    leg.endTimeLabel,
                    style: const TextStyle(
                      fontSize: 11,
                      color: HopHkTheme.textSecondary,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            // Center column: vertical colored line / walk icon.
            SizedBox(
              width: 18,
              child: Column(
                children: [
                  Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: lineColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                  Expanded(
                    child: Container(
                      width: leg.isWalk ? 2 : 4,
                      color: lineColor,
                      margin: const EdgeInsets.symmetric(vertical: 2),
                    ),
                  ),
                  Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      shape: BoxShape.circle,
                      border: Border.all(color: lineColor, width: 2),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            // Right column: badge + fare, stops, section fare, next departures.
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (leg.isWalk) ...[
                        const Icon(
                          Icons.directions_walk,
                          size: 16,
                          color: HopHkTheme.textSecondary,
                        ),
                        if (leg.onTapWalk != null) ...[
                          const SizedBox(width: 4),
                          const Icon(
                            Icons.map_outlined,
                            size: 14,
                            color: HopHkTheme.primaryInk,
                          ),
                        ],
                      ] else
                        InkWell(
                          key: Key('timeline_route_badge_$legIndex'),
                          borderRadius: BorderRadius.circular(6),
                          onTap: leg.onTapStops,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: leg.color,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              leg.badgeLabel,
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w800,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          leg.directionLabel,
                          style: const TextStyle(
                            fontSize: 12,
                            color: HopHkTheme.textSecondary,
                          ),
                        ),
                      ),
                      if (leg.fareLabel.isNotEmpty)
                        Text(
                          leg.fareLabel,
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: HopHkTheme.textPrimary,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${leg.fromStopName} → ${leg.toStopName}',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: HopHkTheme.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Wrap(
                    spacing: 8,
                    runSpacing: 2,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        leg.durationLabel,
                        style: const TextStyle(
                          fontSize: 12,
                          color: HopHkTheme.textSecondary,
                        ),
                      ),
                      if (leg.isTight)
                        const _TagPill(
                          key: Key('timeline_tight_badge'),
                          label: '時間緊迫',
                          bg: Color(0xFFFEF3C7),
                          fg: Color(0xFF92400E),
                        ),
                      if (leg.stopCount != null && !leg.isWalk)
                        InkWell(
                          onTap: leg.onTapStops,
                          child: Text(
                            '${leg.stopCount} 站 ›',
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: HopHkTheme.primaryInk,
                            ),
                          ),
                        ),
                    ],
                  ),
                  if (leg.walkHint != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      leg.walkHint!,
                      style: const TextStyle(
                        fontSize: 11,
                        color: HopHkTheme.textSecondary,
                      ),
                    ),
                  ],
                  if (leg.sectionFareNote != null) ...[
                    const SizedBox(height: 3),
                    Text(
                      leg.sectionFareNote!,
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF92400E),
                      ),
                    ),
                  ],
                  if (leg.nextDeparturesLabel != null) ...[
                    const SizedBox(height: 3),
                    Text(
                      leg.nextDeparturesLabel!,
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF137333),
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
    if (leg.isWalk && leg.onTapWalk != null) {
      return InkWell(
        key: Key('timeline_walk_leg_$legIndex'),
        borderRadius: BorderRadius.circular(8),
        onTap: leg.onTapWalk,
        child: rowContent,
      );
    }
    return rowContent;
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
