import 'package:material_ui/material_ui.dart';

import '../../routing/ferry_variant_logic.dart';
import '../theme/hophk_theme.dart';

/// Colour bar segment for collapsed itinerary cards.
///
/// Strict rules (S24-Fix-1):
/// - NO minutes text anywhere on the bar.
/// - NO arrows (`→`) between segments — horizontal spacing only.
/// - Walk segment: walking person icon ONLY (`Icons.directions_walk_rounded`),
///   transparent background (NO background color).
/// - Bus / GMB / Ferry / Tram segment: official operator color pill + matching
///   mode icon + route code ONLY (NO operator name text).
/// - MTR / Light Rail segment: NO `港鐵` text — MTR line name (e.g. `港島綫`,
///   `荃灣綫`, `屯馬綫`) + official MTR color + rail icon.
class ItineraryBarSegment {
  const ItineraryBarSegment({
    required this.durationSec,
    required this.color,
    this.isWalk = false,
    this.label,
    this.foregroundColor,
    this.icon,
  });

  final int durationSec;
  final Color color;
  final bool isWalk;
  final String? label;
  final Color? foregroundColor;
  final IconData? icon;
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
    this.modeIcon,
    this.badgeForegroundColor,
    this.statusTone,
    this.transferLabel,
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
  final IconData? modeIcon;
  final Color? badgeForegroundColor;
  final ServiceStatusTone? statusTone;
  final String? transferLabel;
}

class _Palette {
  const _Palette({
    required this.isDark,
    required this.textPrimary,
    required this.textSecondary,
    required this.border,
    required this.subtleFill,
    required this.accentInk,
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
  });

  final bool isDark;
  final Color textPrimary;
  final Color textSecondary;
  final Color border;
  final Color subtleFill;
  final Color accentInk;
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

  static _Palette of(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    if (isDark) {
      return const _Palette(
        isDark: true,
        textPrimary: HopHkDarkTokens.textPrimary,
        textSecondary: HopHkDarkTokens.textSecondary,
        border: HopHkDarkTokens.cardBorder,
        subtleFill: Color(0xFF1E293B),
        accentInk: HopHkDarkTokens.primaryInk,
        cardBg: HopHkDarkTokens.cardSurface,
        fastestBg: Color(0xFF14532D),
        fastestFg: Color(0xFFBBF7D0),
        cheapestBg: Color(0xFF1E3A8A),
        cheapestFg: Color(0xFFBFDBFE),
        bbiBg: Color(0xFF14532D),
        bbiFg: Color(0xFF86EFAC),
        amberBg: Color(0xFF78350F),
        amberFg: Color(0xFFFDE68A),
        amberText: Color(0xFFFCD34D),
        nextDepText: Color(0xFF4ADE80),
        walkLine: Color(0xFF64748B),
      );
    }
    return const _Palette(
      isDark: false,
      textPrimary: HopHkTheme.textPrimary,
      textSecondary: HopHkTheme.textSecondary,
      border: HopHkTheme.cardBorder,
      subtleFill: Color(0xFFF1F5F9),
      accentInk: HopHkTheme.primaryInk,
      cardBg: HopHkTheme.cardSurface,
      fastestBg: Color(0xFFE6F4EA),
      fastestFg: Color(0xFF137333),
      cheapestBg: Color(0xFFEFF6FF),
      cheapestFg: Color(0xFF1E40AF),
      bbiBg: Color(0xFFDCFCE7),
      bbiFg: Color(0xFF166534),
      amberBg: Color(0xFFFEF3C7),
      amberFg: Color(0xFF92400E),
      amberText: Color(0xFF92400E),
      nextDepText: Color(0xFF137333),
      walkLine: Color(0xFF94A3B8),
    );
  }
}

/// Reusable Journey Planner Itinerary Card (collapsed summary + expanded timeline).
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
    this.destinationLabel,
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
  final bool hasBbiDiscount;
  final String? departureClockLabel;
  final String? destinationLabel;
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
    final transferText = transferCount == 0 ? '直達' : '轉 $transferCount 次';
    final cleanBoarding = boardingStopName.trim();
    final boardingLineText = cleanBoarding.isEmpty
        ? countdownLabel
        : (countdownLabel.isNotEmpty
            ? '$countdownLabel · 於 $cleanBoarding 上車'
            : '於 $cleanBoarding 上車');
    final finalDest = (destinationLabel != null &&
            destinationLabel!.trim().isNotEmpty)
        ? destinationLabel!.trim()
        : (timelineLegs.isNotEmpty ? timelineLegs.last.toStopName.trim() : '');

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      color: p.cardBg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
        side: BorderSide(color: p.border),
      ),
      child: InkWell(
        onTap: onToggleExpanded,
        borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Row 1: total mins + arrival + badges (left) | fare + pills (right)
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
                    ),
                  ),
                  const SizedBox(width: 8),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        fareLabel,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: p.textPrimary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      if (hasBbiDiscount || hasSectionFare) ...[
                        const SizedBox(height: 3),
                        Wrap(
                          alignment: WrapAlignment.end,
                          spacing: 4,
                          runSpacing: 2,
                          crossAxisAlignment: WrapCrossAlignment.center,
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
                  ),
                ],
              ),
              const SizedBox(height: 10),
              // Row 2: Consistent Colour Bar (no minutes, no arrows, transparent walk icon, official pills)
              _ProportionalColorBar(
                key: const Key('itinerary_proportional_bar'),
                segments: segments,
                palette: p,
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
                      boardingLineText,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    transferText,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: p.textSecondary,
                    ),
                  ),
                ],
              ),
              if (expanded) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Divider(height: 1, color: p.border),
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
                          color: p.subtleFill,
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Text(
                          '$departureClockLabel 出發 · 預計 $arrivalClockLabel 到達',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: p.textPrimary,
                            fontFeatures: const [FontFeature.tabularFigures()],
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
                const SizedBox(height: 14),
                // Vertical timeline.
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
  const _ProportionalColorBar({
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
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final seg in segments)
          if (seg.isWalk)
            Container(
              color: Colors.transparent,
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Icon(
                Icons.directions_walk_rounded,
                size: 18,
                color: palette.textSecondary,
              ),
            )
          else if (seg.label != null && seg.label!.trim().isNotEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: seg.color,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    seg.icon ?? Icons.directions_bus_rounded,
                    size: 14,
                    color: seg.foregroundColor ?? Colors.white,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    seg.label!.trim(),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: seg.foregroundColor ?? Colors.white,
                      height: 1.1,
                    ),
                  ),
                ],
              ),
            )
          else
            Container(
              width: 32,
              height: 12,
              decoration: BoxDecoration(
                color: seg.color,
                borderRadius: BorderRadius.circular(6),
              ),
            ),
      ],
    );
  }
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
    if (leg.isWalk) {
      return _buildWalkRow(context);
    }
    return _buildTransitRow(context);
  }

  Widget _buildWalkRow(BuildContext context) {
    final p = palette;
    final targetName = leg.toStopName.trim().isNotEmpty
        ? leg.toStopName.trim()
        : leg.fromStopName.trim();
    final transferText = (leg.transferLabel != null &&
            leg.transferLabel!.trim().isNotEmpty)
        ? leg.transferLabel!.trim()
        : (leg.fareLabel.trim().isNotEmpty ? leg.fareLabel.trim() : '');
    final secondaryParts = <String>[
      if (leg.durationLabel.trim().isNotEmpty) leg.durationLabel.trim(),
      if (transferText.isNotEmpty &&
          !leg.durationLabel.contains(transferText))
        transferText,
      if (leg.walkHint != null &&
          leg.walkHint!.trim().isNotEmpty &&
          !leg.durationLabel.contains(leg.walkHint!.trim()))
        leg.walkHint!.trim(),
    ];
    final secondaryLine = secondaryParts.join(' · ');

    final content = Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Left rail: exact HH:MM clock timestamp.
            SizedBox(
              width: 50,
              child: Align(
                alignment: Alignment.topRight,
                child: Text(
                  leg.startTimeLabel,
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
            // Center rail: walk icon dot + subtle vertical connector.
            SizedBox(
              width: 20,
              child: Column(
                children: [
                  Icon(
                    Icons.directions_walk_rounded,
                    size: 16,
                    color: p.textSecondary,
                  ),
                  Expanded(
                    child: Container(
                      width: 2,
                      margin: const EdgeInsets.symmetric(vertical: 3),
                      color: p.walkLine,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            // Right column: consistent Line 1 (前往 <target>) above Line 2 (步行 X 分鐘（約 Y 米）...).
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '前往 $targetName',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: p.textPrimary,
                    ),
                  ),
                  if (secondaryLine.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Wrap(
                      spacing: 6,
                      runSpacing: 3,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          secondaryLine,
                          style: TextStyle(
                            fontSize: 12,
                            color: p.textSecondary,
                          ),
                        ),
                        if (leg.isTight)
                          _TagPill(
                            key: const Key('timeline_tight_badge'),
                            label: '時間緊迫',
                            bg: p.amberBg,
                            fg: p.amberFg,
                          ),
                      ],
                    ),
                  ] else if (leg.isTight) ...[
                    const SizedBox(height: 3),
                    _TagPill(
                      key: const Key('timeline_tight_badge'),
                      label: '時間緊迫',
                      bg: p.amberBg,
                      fg: p.amberFg,
                    ),
                  ],
                ],
              ),
            ),
            if (leg.onTapWalk != null) ...[
              const SizedBox(width: 8),
              Center(
                child: Icon(
                  Icons.map_outlined,
                  size: 20,
                  color: p.accentInk,
                ),
              ),
            ],
          ],
        ),
      ),
    );

    if (leg.onTapWalk != null) {
      return InkWell(
        key: Key('timeline_walk_leg_$legIndex'),
        borderRadius: BorderRadius.circular(8),
        onTap: leg.onTapWalk,
        child: content,
      );
    }
    return content;
  }

  Widget _buildTransitRow(BuildContext context) {
    final p = palette;
    final badgeFg = leg.badgeForegroundColor ?? Colors.white;
    final icon = leg.modeIcon ?? Icons.directions_bus_rounded;
    final dotTone = leg.statusTone ?? ServiceStatusTone.normal;

    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Left rail: boarding & alighting HH:MM clock timestamps.
            SizedBox(
              width: 50,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    leg.startTimeLabel,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: p.textPrimary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  Text(
                    leg.endTimeLabel,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: p.textSecondary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            // Center rail: solid boarding dot + official-color bar + hollow alighting dot.
            SizedBox(
              width: 20,
              child: Column(
                children: [
                  const SizedBox(height: 3),
                  Container(
                    width: 11,
                    height: 11,
                    decoration: BoxDecoration(
                      color: leg.color,
                      shape: BoxShape.circle,
                    ),
                  ),
                  Expanded(
                    child: Container(
                      width: 4,
                      color: leg.color,
                      margin: const EdgeInsets.symmetric(vertical: 2),
                    ),
                  ),
                  Container(
                    width: 11,
                    height: 11,
                    decoration: BoxDecoration(
                      color: p.cardBg,
                      shape: BoxShape.circle,
                      border: Border.all(color: leg.color, width: 2.5),
                    ),
                  ),
                  const SizedBox(height: 2),
                ],
              ),
            ),
            const SizedBox(width: 10),
            // Right column: uniform transit segment layout.
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Row 1: status dot + tappable mode-icon badge + headsign + fare
                      Row(
                        children: [
                          ServiceStatusIndicator(tone: dotTone, dotSize: 8),
                          const SizedBox(width: 6),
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
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              leg.directionLabel,
                              maxLines: HopHkTheme.isLargeText(context) ? null : 1,
                              overflow: HopHkTheme.isLargeText(context)
                                  ? null
                                  : TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: p.textSecondary,
                              ),
                            ),
                          ),
                          if (leg.fareLabel.isNotEmpty) ...[
                            const SizedBox(width: 6),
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
                      const SizedBox(height: 5),
                      // Row 2: 於 <boarding stop> 上車 (includes platform for MTR)
                      Text(
                        '於 ${leg.fromStopName} 上車',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: p.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 3),
                      // Row 3: next departures + duration + tight pill + tappable N 站 ›
                      Wrap(
                        spacing: 8,
                        runSpacing: 3,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (leg.nextDeparturesLabel != null)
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
                          Text(
                            leg.durationLabel,
                            style: TextStyle(
                              fontSize: 12,
                              color: p.textSecondary,
                            ),
                          ),
                          if (leg.isTight)
                            _TagPill(
                              key: const Key('timeline_tight_badge'),
                              label: '時間緊迫',
                              bg: p.amberBg,
                              fg: p.amberFg,
                            ),
                          if (leg.stopCount != null)
                            InkWell(
                              onTap: leg.onTapStops,
                              child: Text(
                                '${leg.stopCount} 站 ›',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: p.accentInk,
                                ),
                              ),
                            ),
                        ],
                      ),
                      if (leg.sectionFareNote != null) ...[
                        const SizedBox(height: 3),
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
                  const SizedBox(height: 8),
                  // Alighting row aligned with endTimeLabel
                  Text(
                    '於 ${leg.toStopName} 下車',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: p.textSecondary,
                    ),
                  ),
                ],
              ),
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
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 50,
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
          const SizedBox(
            width: 20,
            child: Icon(
              Icons.location_on_rounded,
              size: 18,
              color: Color(0xFFDC2626),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '到達 $destinationLabel',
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
