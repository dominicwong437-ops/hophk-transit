import 'package:material_ui/material_ui.dart';

import '../../data/models.dart';
import '../route_service_status.dart';
import '../theme/hophk_theme.dart';

/// Displays a route direction's timetable with interactive tabs for the 3
/// canonical Hong Kong day types (`星期一至五`, `星期六`, `星期日及公眾假期`).
///
/// Shares [activeFrequencyBand] as the single source of truth with the Route
/// Detail status row interval, and never invents headway bands when only
/// first/last service times exist.
class RouteTimetableView extends StatefulWidget {
  const RouteTimetableView({
    super.key,
    required this.frequencies,
    required this.firstLast,
    required this.referenceTime,
    this.selectedDayType,
    this.onDayTypeChanged,
    this.ferryVariants = const [],
    this.departures = const [],
  });

  final List<FrequencyInfo> frequencies;
  final List<FirstLastInfo> firstLast;
  final DateTime referenceTime;
  final List<FerryVariantInfo> ferryVariants;
  final List<RouteDepartureInfo> departures;

  /// Optional controlled day-type key (`WEEKDAY`, `SAT`, `SUN_PH`) so parent
  /// screens preserve the selected tab across direction toggles.
  final String? selectedDayType;
  final ValueChanged<String>? onDayTypeChanged;

  static const List<String> sectionOrder = ['WEEKDAY', 'SAT', 'SUN_PH'];

  @override
  State<RouteTimetableView> createState() => _RouteTimetableViewState();
}

class _RouteTimetableViewState extends State<RouteTimetableView> {
  late String _localDayType;

  @override
  void initState() {
    super.initState();
    _localDayType = widget.selectedDayType ??
        resolveDayTypeForDate(widget.referenceTime);
  }

  @override
  void didUpdateWidget(covariant RouteTimetableView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedDayType != null &&
        widget.selectedDayType != _localDayType) {
      _localDayType = widget.selectedDayType!;
    }
  }

  String get _effectiveDayType => widget.selectedDayType ?? _localDayType;

  void _selectDayType(String dayType) {
    setState(() => _localDayType = dayType);
    widget.onDayTypeChanged?.call(dayType);
  }

  bool _isSameBand(FrequencyInfo a, FrequencyInfo? b) {
    if (b == null) return false;
    return a.startTime == b.startTime &&
        a.endTime == b.endTime &&
        a.headwaySec == b.headwaySec &&
        inferFrequencyDayType(a) == inferFrequencyDayType(b);
  }

  FrequencyInfo? _activeBandForTab(String dayType, List<FrequencyInfo> bands) {
    if (bands.isEmpty) return null;
    if (dayType != resolveDayTypeForDate(widget.referenceTime)) {
      return null;
    }
    return activeFrequencyBand(widget.frequencies, widget.referenceTime);
  }

  FirstLastInfo? _firstLastForSection(String dayType) {
    final keys = switch (dayType) {
      'SAT' => const ['SAT', 'SATURDAY', 'ALL', 'DAILY'],
      'SUN_PH' => const ['HOLIDAY', 'SUN', 'SUN_PH', 'ALL', 'DAILY'],
      _ => const ['WEEKDAY', 'WK', 'MF', 'ALL', 'DAILY'],
    };
    for (final k in keys) {
      for (final row in widget.firstLast) {
        if (row.dayType.trim().toUpperCase() == k &&
            row.firstTime.trim().isNotEmpty &&
            row.lastTime.trim().isNotEmpty) {
          return row;
        }
      }
    }
    return null;
  }

  List<RouteDepartureInfo> _departuresForSection(String dayType) {
    if (widget.departures.isEmpty) return const [];
    final keys = switch (dayType) {
      'SAT' => const ['SAT', 'SATURDAY', 'SAT_SUN', 'SAT_SUN_PH', 'ALL', 'DAILY'],
      'SUN_PH' => const ['SUN_PH', 'HOLIDAY', 'SUN', 'SAT_SUN', 'SAT_SUN_PH', 'ALL', 'DAILY'],
      _ => const ['WEEKDAY', 'WK', 'MF', 'MON_FRI', 'ALL', 'DAILY'],
    };
    final matched = widget.departures.where((d) {
      final dt = d.dayType.trim().toUpperCase();
      return dt.isEmpty || keys.contains(dt);
    }).toList(growable: false);
    return matched;
  }

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final grouped = groupTimetableByDayType(widget.frequencies);
    final activeDayType = resolveDayTypeForDate(widget.referenceTime);
    final selected = _effectiveDayType;

    final hasAnyFreq =
        grouped.values.any((bands) => bands.isNotEmpty);
    final hasAnyFl = widget.firstLast.any(
      (r) => r.firstTime.trim().isNotEmpty && r.lastTime.trim().isNotEmpty,
    );
    final hasAnyVariants = widget.ferryVariants.isNotEmpty;
    final hasAnyDeps = widget.departures.isNotEmpty;

    if (!hasAnyFreq && !hasAnyFl && !hasAnyVariants && !hasAnyDeps) {
      return Container(
        key: const Key('route_timetable_empty'),
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: colors.cardSurface,
          borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
          border: Border.all(color: colors.cardBorder),
        ),
        child: Center(
          child: Text(
            '暫無班次資料',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: colors.textSecondary,
            ),
          ),
        ),
      );
    }

    final selectedBands = grouped[selected] ?? const [];
    final displayBands = collapseDisplayFrequencyBands(selectedBands);
    final selectedActiveBand = _activeBandForTab(selected, selectedBands);
    final dayVariants = _variantsForSection(selected);
    final dayDepartures = _departuresForSection(selected);

    return Column(
      key: const Key('route_timetable_view'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          key: const Key('route_timetable_tabs'),
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            color: colors.cardSurface,
            borderRadius: BorderRadius.circular(HopHkTheme.radiusChip),
            border: Border.all(color: colors.cardBorder),
          ),
          child: Row(
            children: [
              for (final dayType in RouteTimetableView.sectionOrder)
                Expanded(
                  child: _buildTabButton(
                    colors: colors,
                    dayType: dayType,
                    isSelected: dayType == selected,
                    isToday: dayType == activeDayType,
                  ),
                ),
            ],
          ),
        ),
        _buildDaySection(
          colors: colors,
          dayType: selected,
          bands: displayBands,
          departures: dayDepartures,
          fl: _firstLastForSection(selected),
          isActiveDay: selected == activeDayType,
          activeBand: selectedActiveBand,
        ),
        if (dayVariants.isNotEmpty)
          _buildFerryVariantsCard(
            colors,
            dayVariants,
            isActiveDay: selected == activeDayType,
          ),
      ],
    );
  }

  List<FerryVariantInfo> _variantsForSection(String dayType) {
    final keys = switch (dayType) {
      'SAT' => const ['SAT', 'SATURDAY', 'WEEKEND', 'SAT_SUN_PH', 'ALL', 'DAILY'],
      'SUN_PH' => const ['HOLIDAY', 'SUN', 'SUN_PH', 'WEEKEND', 'SAT_SUN_PH', 'ALL', 'DAILY'],
      _ => const ['WEEKDAY', 'WK', 'MF', 'MON_FRI', 'ALL', 'DAILY'],
    };
    final matched = widget.ferryVariants.where((v) {
      final dt = v.dayType.trim().toUpperCase();
      return dt.isEmpty || keys.contains(dt);
    }).toList(growable: false);
    return matched.isNotEmpty ? matched : widget.ferryVariants;
  }

  Widget _buildFerryVariantsCard(
    HopHkColors colors,
    List<FerryVariantInfo> variants, {
    required bool isActiveDay,
  }) {
    final refSec = isActiveDay ? dateTimeToServiceSec(widget.referenceTime) : null;
    String? vesselStatusTag(FerryVariantInfo v) {
      if (refSec == null) return null;
      final fRaw = v.firstTime?.trim();
      final lRaw = v.lastTime?.trim();
      if (fRaw == null || fRaw.isEmpty || lRaw == null || lRaw.isEmpty) return null;
      final fNoWrap = parseServiceTimeSec(fRaw, wrapEarlyMorning: false);
      var fSec = parseServiceTimeSec(fRaw);
      var lSec = parseServiceTimeSec(lRaw);
      if (fNoWrap != null && fSec != null && lSec != null && fSec > lSec && fNoWrap < lSec) {
        fSec = fNoWrap;
      }
      if (fSec == null || lSec == null) return null;
      if (lSec < fSec) lSec += 24 * 3600;
      var effRef = refSec;
      if (lSec >= 24 * 3600 && effRef < fSec && effRef + 24 * 3600 <= lSec) {
        effRef += 24 * 3600;
      }
      if (effRef > lSec) return '已過尾班';
      final remMin = ((lSec - effRef) / 60.0).ceil();
      if (remMin >= 0 && remMin <= 30) return '近尾班船';
      return null;
    }

    return Container(
      key: const Key('route_timetable_ferry_variants'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colors.cardSurface,
        borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
        border: Border.all(color: colors.cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '船種及票價',
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              color: colors.textPrimary,
            ),
          ),
          const SizedBox(height: 8),
          for (final v in variants)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                v.displayLabelZh.isNotEmpty ? v.displayLabelZh : '一般班次',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: colors.textPrimary,
                                ),
                              ),
                            ),
                            if (vesselStatusTag(v) != null) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                decoration: BoxDecoration(
                                  color: vesselStatusTag(v) == '近尾班船'
                                      ? colors.etaSchedBg
                                      : colors.etaStaleBg,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  vesselStatusTag(v)!,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: vesselStatusTag(v) == '近尾班船'
                                        ? colors.etaSchedFg
                                        : colors.textMuted,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        if ((v.firstTime ?? '').isNotEmpty && (v.lastTime ?? '').isNotEmpty)
                          Text(
                            '首班 ${formatShortHhMm(v.firstTime!)} · 尾班 ${formatShortHhMm(v.lastTime!)}'
                            '${v.headwayMinSec != null && v.headwayMinSec! > 0 ? ' · 約 ${(v.headwayMinSec! / 60).round()} 分鐘一班' : ''}',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: colors.textSecondary,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                      ],
                    ),
                  ),
                  Text(
                    v.fareFullCents != null
                        ? '\$${(v.fareFullCents! / 100).toStringAsFixed(1)}'
                        : '車費未提供',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: v.fareFullCents != null ? colors.textPrimary : colors.textMuted,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildTabButton({
    required HopHkColors colors,
    required String dayType,
    required bool isSelected,
    required bool isToday,
  }) {
    final label = switch (dayType) {
      'SAT' => '星期六',
      'SUN_PH' => '星期日及公眾假期',
      _ => '星期一至五',
    };
    return Material(
      color: isSelected ? colors.selectedBg : Colors.transparent,
      borderRadius: BorderRadius.circular(HopHkTheme.radiusChip - 3),
      child: InkWell(
        key: Key('route_timetable_tab_$dayType'),
        onTap: () => _selectDayType(dayType),
        borderRadius: BorderRadius.circular(HopHkTheme.radiusChip - 3),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
          child: Text(
            isToday ? '$label · 今日' : label,
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
              color: isSelected ? colors.selectedFg : colors.textSecondary,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDaySection({
    required HopHkColors colors,
    required String dayType,
    required List<DisplayFrequencyBand> bands,
    required List<RouteDepartureInfo> departures,
    required FirstLastInfo? fl,
    required bool isActiveDay,
    required FrequencyInfo? activeBand,
  }) {
    final title = dayTypeLabelZh(dayType);
    final refSec = isActiveDay ? dateTimeToServiceSec(widget.referenceTime) : null;
    int? nextDepIdx;
    if (refSec != null && departures.isNotEmpty) {
      for (var i = 0; i < departures.length; i++) {
        final s = parseServiceTimeSec(departures[i].depTime);
        if (s != null && s >= refSec) {
          nextDepIdx = i;
          break;
        }
      }
    }
    return Container(
      key: Key('route_timetable_section_$dayType'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colors.cardSurface,
        borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
        border: Border.all(
          color: isActiveDay ? colors.accentTeal : colors.cardBorder,
          width: isActiveDay ? 1.2 : 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: colors.textPrimary,
                ),
              ),
              if (isActiveDay) ...[
                const SizedBox(width: 8),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: colors.selectedBg,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '今日',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: colors.selectedFg,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          if (departures.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                '開出時間（共 ${departures.length} 班）',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: colors.textSecondary,
                ),
              ),
            ),
            Wrap(
              key: Key('route_timetable_departures_$dayType'),
              spacing: 6,
              runSpacing: 6,
              children: [
                for (var i = 0; i < departures.length; i++)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: i == nextDepIdx
                          ? colors.accentTeal.withValues(alpha: 0.16)
                          : colors.surfaceBg,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: i == nextDepIdx
                            ? colors.accentTeal
                            : colors.cardBorder,
                      ),
                    ),
                    child: Text(
                      formatShortHhMm(departures[i].depTime),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight:
                            i == nextDepIdx ? FontWeight.w700 : FontWeight.w500,
                        color: i == nextDepIdx
                            ? colors.accentTeal
                            : colors.textPrimary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
              ],
            ),
            if (bands.isNotEmpty) const SizedBox(height: 10),
          ],
          if (bands.isNotEmpty)
            for (var i = 0; i < bands.length; i++)
              _buildBandRow(
                colors: colors,
                dayType: dayType,
                index: i,
                band: bands[i],
                isActive: activeBand != null &&
                    bands[i].sourceBands.any((s) => _isSameBand(s, activeBand)),
              )
          else if (departures.isEmpty && fl != null)
            Container(
              key: Key('route_timetable_first_last_only_$dayType'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: colors.surfaceBg,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '首班車 ${formatShortHhMm(fl.firstTime)} · 尾班車 ${formatShortHhMm(fl.lastTime)}',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: colors.textPrimary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                  Text(
                    '暫無班次資料',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: colors.textMuted,
                    ),
                  ),
                ],
              ),
            )
          else
            Text(
              '暫無班次資料',
              style: TextStyle(
                fontSize: 12.5,
                color: colors.textMuted,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildBandRow({
    required HopHkColors colors,
    required String dayType,
    required int index,
    required DisplayFrequencyBand band,
    required bool isActive,
  }) {
    final start = formatShortHhMm(band.startTime);
    final end = formatShortHhMm(band.endTime);
    return Container(
      key: Key(
        isActive
            ? 'route_timetable_active_band_${dayType}_$index'
            : 'route_timetable_band_${dayType}_$index',
      ),
      margin: const EdgeInsets.only(bottom: 4),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: isActive
            ? colors.accentTeal.withValues(alpha: 0.14)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        border: isActive
            ? Border.all(color: colors.accentTeal, width: 1)
            : null,
      ),
      child: Row(
        children: [
          Text(
            '$start – $end',
            style: TextStyle(
              fontSize: 13,
              fontWeight: isActive ? FontWeight.w700 : FontWeight.w500,
              color: colors.textPrimary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          if (isActive) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
              decoration: BoxDecoration(
                color: colors.accentTeal,
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Text(
                '目前時段',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
            ),
          ],
          const Spacer(),
          Text(
            band.headwayLabelZh,
            style: TextStyle(
              fontSize: 13,
              fontWeight: isActive ? FontWeight.w700 : FontWeight.w600,
              color: isActive ? colors.accentTeal : colors.textSecondary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}
