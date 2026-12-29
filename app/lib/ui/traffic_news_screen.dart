import 'package:material_ui/material_ui.dart';

import '../data/traffic_news_filter.dart';
import '../disruptions/disruption_coordinator.dart';
import '../disruptions/disruption_models.dart';
import '../routing/disruption_overlay.dart';
import 'theme/hophk_theme.dart';

/// Page: 交通消息 (UI Stage 4).
///
/// Two focused sections:
/// 1. **港鐵重鐵**: compact 2-column grid of the EXACT 10 MTR Heavy Rail lines
///    using official line colors and dot/icon-only [ServiceStatusIndicator]
///    (ZERO redundant status prose like 「服務正常」; strictly NO 高鐵/城際/輕鐵).
/// 2. **運輸署交通消息**: HK-local only TD Special Traffic News filtered via
///    [filterHkLocalIncidents] (excludes 高鐵 / XRL / 廣深港 / 內地 / 大陸 / etc.).
class TrafficNewsScreen extends StatefulWidget {
  const TrafficNewsScreen({
    super.key,
    this.disruptionCoordinator,
    this.initialSnapshot,
    this.nowFn,
    this.onOpenSettings,
  });

  final DisruptionCoordinator? disruptionCoordinator;
  final DisruptionSnapshot? initialSnapshot;
  final DateTime Function()? nowFn;
  final VoidCallback? onOpenSettings;

  @override
  State<TrafficNewsScreen> createState() => _TrafficNewsScreenState();
}

class _TrafficNewsScreenState extends State<TrafficNewsScreen> {
  DisruptionSnapshot? _snapshot;
  bool _loading = false;
  final Set<String> _expandedIncidentIds = <String>{};

  DateTime _nowUtc() => (widget.nowFn ?? DateTime.now)().toUtc();

  /// Returns exact notice title matching RouteDetailScreen._showStatusDetailSheet.
  String _noticeTitle(TrafficIncident inc) =>
      inc.titleCn.isNotEmpty ? inc.titleCn : inc.titleEn;

  /// Returns exact notice body matching RouteDetailScreen._showStatusDetailSheet.
  String _noticeContent(TrafficIncident inc) =>
      inc.contentCn.isNotEmpty ? inc.contentCn : inc.contentEn;

  @override
  void initState() {
    super.initState();
    _snapshot = widget.initialSnapshot ??
        widget.disruptionCoordinator?.currentSnapshot;
    if (widget.initialSnapshot == null && widget.disruptionCoordinator != null) {
      _refresh(force: false);
    }
  }

  Future<void> _refresh({bool force = true}) async {
    final coord = widget.disruptionCoordinator;
    if (coord == null) return;
    setState(() => _loading = true);
    try {
      final snap = await coord.refresh(force: force);
      if (!mounted) return;
      setState(() {
        _snapshot = snap;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  String _relativeTimeLabel(DateTime observedUtc, DateTime nowUtc) {
    final diff = nowUtc.difference(observedUtc.toUtc());
    if (diff.inMinutes < 1) return '剛剛';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分鐘前';
    if (diff.inHours < 24) return '${diff.inHours} 小時前';
    return '${diff.inDays} 日前';
  }

  void _showIncidentDetailSheet(
    BuildContext context, {
    required HopHkColors colors,
    required String lineNameZh,
    required TrafficIncident inc,
  }) {
    final title = _noticeTitle(inc);
    final body = _noticeContent(inc);
    final isSuspended = inc.severity == DisruptionSeverity.suspended;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: colors.cardSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetCtx) {
        return SafeArea(
          child: Padding(
            key: const Key('traffic_news_line_sheet'),
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 14),
                    decoration: BoxDecoration(
                      color: colors.cardBorder,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Row(
                  children: [
                    ServiceStatusIndicator(
                      tone: isSuspended
                          ? ServiceStatusTone.red
                          : ServiceStatusTone.amber,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        lineNameZh,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                          color: colors.textPrimary,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: Icon(Icons.close_rounded, color: colors.textMuted),
                      onPressed: () => Navigator.of(sheetCtx).pop(),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Flexible(
                  child: SingleChildScrollView(
                    child: Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: colors.surfaceBg,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: colors.cardBorder),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            inc.isSpecialArrangement
                                ? '特別服務安排'
                                : (isSuspended ? '服務暫停' : '服務延誤'),
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: isSuspended
                                  ? const Color(0xFFDC2626)
                                  : const Color(0xFFD97706),
                            ),
                          ),
                          if (title.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              title,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                color: colors.textPrimary,
                              ),
                            ),
                          ],
                          if (body.isNotEmpty) ...[
                            const SizedBox(height: 6),
                            Text(
                              body,
                              key: const Key('traffic_news_line_sheet_content'),
                              style: TextStyle(
                                fontSize: 13,
                                height: 1.5,
                                color: colors.textSecondary,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  TrafficIncident? _disruptionForLine(
    String lineCode,
    List<TrafficIncident> activeIncidents,
  ) {
    TrafficIncident? special;
    for (final inc in activeIncidents) {
      if (inc.isRail && inc.matchesRailLine(lineCode)) {
        if (!inc.isSpecialArrangement) return inc;
        special ??= inc;
      }
    }
    return special;
  }

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final nowUtc = _nowUtc();
    final allActive = _snapshot?.activeAt(nowUtc) ?? const <TrafficIncident>[];
    final hkIncidents = filterHkLocalIncidents(allActive);
    final roadAndNews = hkIncidents.toList(growable: false);

    return Scaffold(
      backgroundColor: colors.surfaceBg,
      appBar: AppBar(
        backgroundColor: colors.cardSurface,
        foregroundColor: colors.textPrimary,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        title: Text(
          '交通消息',
          style: TextStyle(
            fontWeight: FontWeight.w700,
            color: colors.textPrimary,
          ),
        ),
        actions: [
          IconButton(
            key: const Key('traffic_news_refresh_button'),
            tooltip: '重新整理',
            onPressed: _loading ? null : () => _refresh(force: true),
            icon: _loading
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: colors.accentTeal,
                    ),
                  )
                : Icon(Icons.refresh_rounded, color: colors.textSecondary),
          ),
          if (widget.onOpenSettings != null)
            IconButton(
              key: const Key('traffic_news_settings_button'),
              tooltip: '設定',
              onPressed: widget.onOpenSettings,
              icon: Icon(Icons.settings_outlined, color: colors.textSecondary),
            ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () => _refresh(force: true),
        color: colors.accentTeal,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 108),
          children: [
            Text(
              '港鐵重鐵',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: colors.textPrimary,
              ),
            ),
            const SizedBox(height: 10),
            GridView.builder(
              key: const Key('traffic_news_mtr_grid'),
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                crossAxisSpacing: 10,
                mainAxisSpacing: 10,
                mainAxisExtent: 64,
              ),
              itemCount: kMtrHeavyRailLines.length,
              itemBuilder: (context, idx) {
                final line = kMtrHeavyRailLines[idx];
                final lineColor = HopHkTheme.mtrLineColor(line.code);
                final inc = _disruptionForLine(line.code, hkIncidents);
                final tone = inc == null
                    ? ServiceStatusTone.normal
                    : (inc.severity == DisruptionSeverity.suspended
                        ? ServiceStatusTone.red
                        : ServiceStatusTone.amber);

                return Material(
                  key: Key('mtr_line_card_${line.code}'),
                  color: colors.cardSurface,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
                    side: BorderSide(color: colors.cardBorder),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: inc == null
                        ? null
                        : () => _showIncidentDetailSheet(
                              context,
                              colors: colors,
                              lineNameZh: line.nameZh,
                              inc: inc,
                            ),
                    child: Row(
                      children: [
                        Container(width: 6, color: lineColor),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                line.nameZh,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                  color: colors.textPrimary,
                                ),
                              ),
                              if (inc != null)
                                Text(
                                  inc.isSpecialArrangement
                                      ? '特別服務安排'
                                      : (_noticeTitle(inc).isNotEmpty
                                          ? _noticeTitle(inc)
                                          : inc.displayTitle),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: HopHkTheme.serviceStatusColor(tone),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(right: 12),
                          child: ServiceStatusIndicator(
                            tone: tone,
                            dotSize: 10,
                            iconSize: 18,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: 22),
            Text(
              '運輸署交通消息',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: colors.textPrimary,
              ),
            ),
            const SizedBox(height: 10),
            if (roadAndNews.isEmpty)
              Container(
                key: const Key('traffic_news_empty_card'),
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: colors.cardSurface,
                  borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
                  border: Border.all(color: colors.cardBorder),
                ),
                child: Column(
                  children: [
                    Icon(
                      Icons.check_circle_outline_rounded,
                      size: 36,
                      color: colors.etaLiveFg,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '目前沒有特別交通消息',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: colors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '資料來源：運輸署',
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.textMuted,
                      ),
                    ),
                  ],
                ),
              )
            else
              for (final inc in roadAndNews)
                Builder(
                  builder: (context) {
                    final isExpanded = _expandedIncidentIds.contains(inc.id);
                    final title = _noticeTitle(inc);
                    final body = _noticeContent(inc);
                    final hasBody = body.isNotEmpty;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Material(
                        key: Key('traffic_news_card_${inc.id}'),
                        color: colors.cardSurface,
                        shape: RoundedRectangleBorder(
                          borderRadius:
                              BorderRadius.circular(HopHkTheme.radiusCard),
                          side: BorderSide(color: colors.cardBorder),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: hasBody
                              ? () => setState(() {
                                    if (!_expandedIncidentIds.remove(inc.id)) {
                                      _expandedIncidentIds.add(inc.id);
                                    }
                                  })
                              : null,
                          child: Padding(
                            padding: const EdgeInsets.all(14),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: ServiceStatusIndicator(
                                    tone: inc.severity ==
                                            DisruptionSeverity.suspended
                                        ? ServiceStatusTone.red
                                        : ServiceStatusTone.amber,
                                    iconSize: 18,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      if (inc.isSpecialArrangement) ...[
                                        Container(
                                          margin:
                                              const EdgeInsets.only(bottom: 4),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: colors.etaSchedBg,
                                            borderRadius:
                                                BorderRadius.circular(6),
                                          ),
                                          child: Text(
                                            '特別服務安排',
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              fontWeight: FontWeight.w700,
                                              color: colors.etaSchedFg,
                                            ),
                                          ),
                                        ),
                                      ],
                                      Text(
                                        title.isNotEmpty
                                            ? title
                                            : inc.displayTitle,
                                        style: TextStyle(
                                          fontSize: 14,
                                          fontWeight: FontWeight.w700,
                                          color: colors.textPrimary,
                                        ),
                                      ),
                                      if (hasBody) ...[
                                        const SizedBox(height: 4),
                                        if (isExpanded)
                                          Text(
                                            body,
                                            key: Key(
                                              'traffic_news_content_${inc.id}',
                                            ),
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              height: 1.5,
                                              color: colors.textSecondary,
                                            ),
                                          )
                                        else
                                          Text(
                                            body,
                                            key: Key(
                                              'traffic_news_content_${inc.id}',
                                            ),
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 12,
                                              color: colors.textSecondary,
                                            ),
                                          ),
                                      ],
                                      const SizedBox(height: 6),
                                      Row(
                                        children: [
                                          Text(
                                            _relativeTimeLabel(
                                              inc.observedAtUtc,
                                              nowUtc,
                                            ),
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: colors.textMuted,
                                            ),
                                          ),
                                          if (hasBody) ...[
                                            const Spacer(),
                                            Text(
                                              isExpanded ? '收合' : '查看詳情',
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: FontWeight.w600,
                                                color: colors.accentTeal,
                                              ),
                                            ),
                                            Icon(
                                              isExpanded
                                                  ? Icons.expand_less_rounded
                                                  : Icons.expand_more_rounded,
                                              size: 16,
                                              color: colors.accentTeal,
                                            ),
                                          ],
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
            const SizedBox(height: 8),
            Text(
              '資料來源：香港特別行政區政府運輸署（DATA.GOV.HK）',
              style: TextStyle(fontSize: 11, color: colors.textMuted),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}
