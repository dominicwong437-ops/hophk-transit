import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../data/app_preferences.dart';
import '../data/models.dart';
import '../eta/eta_coordinator.dart';
import '../eta/eta_models.dart';
import '../eta/eta_trust.dart';
import 'theme/hophk_theme.dart';
import 'timeline_formatters.dart';
import 'widgets/eta_status_chip.dart';
import 'widgets/operator_badge.dart';
import 'widgets/ui_state_views.dart';

/// Displays realtime ETA (or explicit static-schedule notice) for a single
/// route stop with a high-contrast Hero Countdown top card.
///
/// UI-ALL-3 rules:
/// - Written Traditional Chinese (書面語) only — zero English dev jargon
///   (`Stop code:`, `Live`, `Scheduled`, `Updated 0s ago`, `Retry`, etc.).
/// - Brightness-aware via [HopHkColors.of] and [HopHkTheme.etaChipColorsOf].
/// - Top bar: Chinese stop name primary, star-only favourite button.
/// - Hero Countdown card: next departure minutes large, `預計 HH:MM 到站`,
///   `即時`/`預定` chip, refresh & reminder actions.
/// - Compact subsequent departures list + bottom `查看整條路線` button.
class StopEtaScreen extends StatefulWidget {
  const StopEtaScreen({
    super.key,
    required this.route,
    required this.stopEntry,
    required this.etaCoordinator,
    this.firstLast = const [],
    this.autoRefreshInterval = kEtaAutoRefreshInterval,
    this.nowFn,
    this.walkDistanceMeters,
    this.onViewRoute,
    this.onSetReminder,
  });

  final TransitRoute route;
  final RouteStopEntry stopEntry;
  final EtaCoordinator etaCoordinator;
  final List<FirstLastInfo> firstLast;
  final Duration autoRefreshInterval;
  final DateTime Function()? nowFn;
  final int? walkDistanceMeters;
  final VoidCallback? onViewRoute;
  final VoidCallback? onSetReminder;

  @override
  State<StopEtaScreen> createState() => _StopEtaScreenState();
}

class _StopEtaScreenState extends State<StopEtaScreen>
    with WidgetsBindingObserver {
  EtaResult? _result;
  bool _loading = true;
  bool _inFlight = false;
  bool _appInForeground = true;
  String? _lastRefreshError;
  Timer? _autoRefreshTimer;

  DateTime _now() => (widget.nowFn ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadEta();
    _startAutoRefreshTimer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (active == _appInForeground) return;
    _appInForeground = active;
    if (active) {
      _startAutoRefreshTimer();
      if (_isRouteVisible()) {
        unawaited(_loadEta(isAutoRefresh: true));
      }
    } else {
      _stopAutoRefreshTimer();
    }
  }

  bool _isRouteVisible() {
    if (!mounted) return false;
    final route = ModalRoute.of(context);
    return route == null || route.isCurrent;
  }

  void _startAutoRefreshTimer() {
    _stopAutoRefreshTimer();
    if (!_appInForeground) return;
    if (widget.autoRefreshInterval <= Duration.zero) return;
    _autoRefreshTimer = Timer.periodic(widget.autoRefreshInterval, (_) {
      if (!mounted || !_appInForeground || !_isRouteVisible()) return;
      unawaited(_loadEta(isAutoRefresh: true));
    });
  }

  void _stopAutoRefreshTimer() {
    _autoRefreshTimer?.cancel();
    _autoRefreshTimer = null;
  }

  @override
  void dispose() {
    _stopAutoRefreshTimer();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _loadEta({bool isAutoRefresh = false}) async {
    if (_inFlight) return;
    _inFlight = true;
    if (!isAutoRefresh || _result == null) {
      if (mounted) setState(() => _loading = true);
    }
    final query = EtaQuery(
      operatorCode: widget.route.operatorCode,
      routeCode: widget.route.routeCode,
      bound: widget.route.bound,
      stopCode: widget.stopEntry.stop.stopCode,
      stopUid: widget.stopEntry.stop.stopUid,
      svcType: widget.route.svcType,
      hasEta: (widget.route.operatorCode == 'TRAM' ||
              widget.route.operatorCode == 'FERRY')
          ? widget.route.supportsLiveEta
          : (widget.stopEntry.hasEta && widget.route.supportsLiveEta),
      seq: widget.stopEntry.seq,
      origEn: widget.route.origEn,
      destEn: widget.route.destEn,
      origZh: widget.route.origZh,
      destZh: widget.route.destZh,
    );
    try {
      final res = await widget.etaCoordinator.fetchEta(query);
      if (!mounted) return;
      setState(() {
        if (res.status == EtaStatus.error &&
            _result != null &&
            _result!.entries.isNotEmpty) {
          _lastRefreshError = '未能更新到站時間，目前顯示上次結果';
        } else {
          _result = res;
          _lastRefreshError = null;
        }
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        if (_result != null) {
          _lastRefreshError = '未能更新到站時間，目前顯示上次結果';
        }
        _loading = false;
      });
    } finally {
      _inFlight = false;
    }
  }

  String _formatClockHm(DateTime? utcTime) {
    if (utcTime == null) return '--:--';
    final hkt = utcTime.toUtc().add(const Duration(hours: 8));
    final hh = hkt.hour.toString().padLeft(2, '0');
    final mm = hkt.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  String _formatAgeZh(Duration age) {
    final secs = age.inSeconds.clamp(0, 86400);
    if (secs < 10) return '剛剛更新';
    if (secs < 60) return '$secs 秒前更新';
    final mins = age.inMinutes;
    return '$mins 分鐘前更新';
  }

  String _sourceKindZh(EtaResult res) {
    switch (res.status) {
      case EtaStatus.live:
        return '即時';
      case EtaStatus.scheduled:
        return '預定';
      case EtaStatus.stale:
        return '資料較舊';
      case EtaStatus.staticOnly:
        return '班次表';
      case EtaStatus.noService:
        return '非服務時間';
      case EtaStatus.error:
        return '未能取得';
    }
  }

  int? _minutesUntil(EtaEntry entry) {
    if (entry.minutes != null) {
      return entry.minutes!.clamp(0, 180);
    }
    if (entry.etaTime == null) return null;
    return entry.etaTime!.difference(_now()).inMinutes.clamp(0, 180);
  }

  String _heroCountdownValue(EtaEntry entry) {
    final mins = _minutesUntil(entry);
    if (mins != null) {
      return mins == 0 ? '即將' : '$mins';
    }
    return entry.formattedCountdown;
  }

  String _heroCountdownUnit(EtaEntry entry) {
    final mins = _minutesUntil(entry);
    if (mins != null) {
      return mins == 0 ? '到站' : '分鐘';
    }
    return '';
  }

  String _dayTypeLabelZh(String raw) {
    switch (raw.trim().toUpperCase()) {
      case 'WEEKDAY':
      case 'WK':
        return '星期一至五';
      case 'SATURDAY':
      case 'SAT':
        return '星期六';
      case 'SUNDAY':
      case 'HOLIDAY':
      case 'SUN':
        return '星期日及公眾假期';
      case 'DAILY':
        return '每日';
      default:
        return raw;
    }
  }

  ServiceStatusTone _statusToneForResult(EtaResult? res) {
    if (res == null) return ServiceStatusTone.normal;
    if (res.status == EtaStatus.error) return ServiceStatusTone.red;
    if (res.status == EtaStatus.noService) return ServiceStatusTone.grey;
    if (res.entries.any((e) => e.isDelayed)) return ServiceStatusTone.amber;
    return ServiceStatusTone.normal;
  }

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final large = HopHkTheme.isLargeText(context);
    final stop = widget.stopEntry.stop;
    final route = widget.route;
    final res = _result;

    final prefs = AppPreferencesScope.maybeOf(context);
    final isFav = prefs?.isFavouriteStop(stop.stopUid) ?? false;
    final isHome = prefs?.homeStop?.stopUid == stop.stopUid;
    final favStop = FavouriteStop(
      stopUid: stop.stopUid,
      nameEn: stop.nameEn,
      nameZh: stop.nameZh,
      operatorCode: stop.operatorCode,
      mode: stop.mode,
      stopCode: stop.stopCode,
      lat: stop.lat,
      lon: stop.lon,
    );

    final stopPrimary = stripConcessionParenthetical(
      stop.nameZh.isNotEmpty ? stop.nameZh : stop.nameEn,
    );
    final stopSecondary =
        stop.nameEn.isNotEmpty && stop.nameEn != stopPrimary
            ? stripConcessionParenthetical(stop.nameEn)
            : '';
    final routeDest = stripConcessionParenthetical(
      route.destZh.isNotEmpty ? route.destZh : route.destEn,
    );

    return Scaffold(
      backgroundColor: colors.surfaceBg,
      appBar: AppBar(
        backgroundColor: colors.cardSurface,
        foregroundColor: colors.textPrimary,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              widget.walkDistanceMeters != null
                  ? '$stopPrimary · ${widget.walkDistanceMeters} 米'
                  : stopPrimary,
              maxLines: large ? null : 1,
              overflow: large ? null : TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: colors.textPrimary,
              ),
            ),
            if (stopSecondary.isNotEmpty)
              Text(
                stopSecondary,
                maxLines: large ? null : 1,
                overflow: large ? null : TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: colors.textSecondary,
                ),
              ),
          ],
        ),
        actions: [
          if (prefs != null)
            IconButton(
              key: const Key('stop_eta_fav_button'),
              tooltip: isFav ? '取消收藏車站' : '收藏此車站',
              onPressed: () => prefs.toggleFavouriteStop(favStop),
              icon: Icon(
                isFav ? Icons.star_rounded : Icons.star_outline_rounded,
                color:
                    isFav ? const Color(0xFFF59E0B) : colors.textSecondary,
              ),
            ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: RefreshIndicator(
              onRefresh: _loadEta,
              color: colors.accentTeal,
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                children: [
                  // Route identity & 4-state status indicator row.
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: colors.cardSurface,
                      borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
                      border: Border.all(color: colors.cardBorder),
                    ),
                    child: Row(
                      children: [
                        OperatorRouteBadge(
                          operatorCode: route.operatorCode,
                          routeCode: route.routeCode,
                          compact: true,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            '往 $routeDest',
                            maxLines: HopHkTheme.isLargeText(context) ? null : 1,
                            overflow: HopHkTheme.isLargeText(context)
                                ? null
                                : TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: colors.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        ServiceStatusIndicator(
                          key: const Key('stop_eta_status_indicator'),
                          tone: _statusToneForResult(res),
                        ),
                        if (prefs != null) ...[
                          const SizedBox(width: 4),
                          IconButton(
                            key: const Key('stop_eta_home_button'),
                            visualDensity: VisualDensity.compact,
                            tooltip: isHome ? '清除住家車站' : '設為住家車站',
                            onPressed: () =>
                                prefs.setHomeStop(isHome ? null : favStop),
                            icon: Icon(
                              isHome
                                  ? Icons.home_rounded
                                  : Icons.home_outlined,
                              size: 19,
                              color: isHome
                                  ? colors.accentTeal
                                  : colors.textSecondary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (_loading)
                    const HopHkLoadingView(message: '正在查詢到站時間…')
                  else if (res != null)
                    _buildResultBody(res, colors),
                  if (widget.firstLast.isNotEmpty) ...[
                    const SizedBox(height: 14),
                    _buildFirstLastCard(colors),
                  ],
                ],
              ),
            ),
          ),
          // Bottom action bar: 查看整條路線.
          SafeArea(
            top: false,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              decoration: BoxDecoration(
                color: colors.cardSurface,
                border: Border(top: BorderSide(color: colors.cardBorder)),
              ),
              child: OutlinedButton.icon(
                key: const Key('stop_eta_view_route_button'),
                onPressed: widget.onViewRoute ??
                    () => Navigator.of(context).maybePop(),
                icon: Icon(
                  Icons.route_rounded,
                  size: 18,
                  color: colors.accentTeal,
                ),
                label: Text(
                  '查看整條路線',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: colors.accentTeal,
                  ),
                ),
                style: OutlinedButton.styleFrom(
                  side: BorderSide(color: colors.accentTeal),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(HopHkTheme.radiusChip),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildResultBody(EtaResult res, HopHkColors colors) {
    final age = etaAge(res, now: _now());
    final trustStale = isEtaTrustStale(res, now: _now());
    final sourceLabel = _sourceKindZh(res);
    final ageLabel = _formatAgeZh(age);
    final updatedClock = _formatClockHm(res.dataTimestamp ?? res.fetchedAt);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Meta row: status chip + source kind + Chinese relative age.
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                EtaStatusChip(status: res.status),
                const SizedBox(width: 6),
                Text(
                  sourceLabel,
                  key: const Key('stop_eta_source_kind'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color:
                        trustStale ? colors.textMuted : colors.textSecondary,
                  ),
                ),
              ],
            ),
            Text(
              '$ageLabel · $updatedClock',
              key: const Key('stop_eta_age_label'),
              style: TextStyle(
                fontSize: 11.5,
                color: colors.textMuted,
              ),
            ),
          ],
        ),
        if (_lastRefreshError != null) ...[
          const SizedBox(height: 8),
          Container(
            key: const Key('stop_eta_refresh_error'),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: colors.dangerBg,
              borderRadius: BorderRadius.circular(HopHkTheme.radiusChip),
              border: Border.all(
                color: colors.dangerFg.withValues(alpha: 0.35),
              ),
            ),
            child: Text(
              _lastRefreshError!,
              style: TextStyle(fontSize: 12, color: colors.dangerFg),
            ),
          ),
        ],
        if (trustStale) ...[
          const SizedBox(height: 8),
          Container(
            key: const Key('stop_eta_stale_banner'),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: colors.etaSchedBg,
              borderRadius: BorderRadius.circular(HopHkTheme.radiusChip),
              border: Border.all(
                color: colors.etaSchedFg.withValues(alpha: 0.4),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  color: colors.etaSchedFg,
                  size: 18,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '到站資料更新時間較久，請下拉重新整理',
                    style: TextStyle(
                      color: colors.etaSchedFg,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 12),
        if (res.status == EtaStatus.staticOnly)
          const HopHkUnverifiedDataNotice(
            message: '此路線暫未提供即時到站資料，請參考以下首末班車時間表',
          )
        else if (res.status == EtaStatus.error)
          HopHkErrorView(
            message: '暫時未能取得即時到站資料，請稍後重試',
            onRetry: _loadEta,
          )
        else if (res.entries.isEmpty)
          const HopHkEmptyView(
            icon: Icons.schedule_outlined,
            title: '暫無即將到站班次',
            subtitle: '請稍後下拉重新整理，或參考首末班車時間',
          )
        else ...[
          // Hero Countdown card for the next departure.
          Opacity(
            key: const Key('stop_eta_entries_opacity'),
            opacity: trustStale ? 0.65 : 1.0,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildHeroCountdownCard(res, res.entries.first, trustStale, colors),
                if (res.entries.length > 1) ...[
                  const SizedBox(height: 12),
                  Padding(
                    padding: const EdgeInsets.only(left: 2, bottom: 6),
                    child: Text(
                      '其後班次',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: colors.textSecondary,
                      ),
                    ),
                  ),
                  ...res.entries.skip(1).toList().asMap().entries.map(
                        (kv) => Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: _buildSubsequentEntryRow(
                            kv.key + 2,
                            kv.value,
                            trustStale,
                            colors,
                          ),
                        ),
                      ),
                ],
              ],
            ),
          ),
          if (res.message != null && res.message!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6, left: 4),
              child: Text(
                res.message!,
                key: const Key('stop_eta_attribution'),
                style: TextStyle(fontSize: 11, color: colors.textMuted),
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildHeroCountdownCard(
    EtaResult res,
    EtaEntry first,
    bool parentStale,
    HopHkColors colors,
  ) {
    final entryStyle = parentStale
        ? EtaTrustStyle.stale
        : (first.isScheduled ? EtaTrustStyle.scheduled : EtaTrustStyle.live);
    final chipColors = HopHkTheme.etaChipColorsOf(context, entryStyle);
    final minutesSummary = res.entries
        .take(3)
        .map(_minutesUntil)
        .whereType<int>()
        .join(' · ');

    final destZh = first.destinationZh.isNotEmpty
        ? first.destinationZh
        : first.destinationEn;

    return Container(
      key: const Key('stop_eta_hero_card'),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: colors.cardSurface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colors.cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 3,
                ),
                decoration: BoxDecoration(
                  color: chipColors.background,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      first.isScheduled
                          ? Icons.schedule_rounded
                          : Icons.sensors,
                      size: 13,
                      color: chipColors.foreground,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      first.isScheduled ? '預定' : '即時',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: chipColors.foreground,
                      ),
                    ),
                  ],
                ),
              ),
              if (first.isDelayed) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: colors.dangerBg,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '延誤',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: colors.dangerFg,
                    ),
                  ),
                ),
              ],
              const Spacer(),
              IconButton(
                key: const Key('stop_eta_hero_refresh_btn'),
                tooltip: '重新整理',
                onPressed: _loadEta,
                icon: Icon(
                  Icons.refresh_rounded,
                  size: 20,
                  color: colors.textSecondary,
                ),
              ),
              IconButton(
                key: const Key('stop_eta_hero_reminder_btn'),
                tooltip: '到站提醒',
                onPressed: widget.onSetReminder ??
                    () {
                      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                        const SnackBar(
                          content: Text('可於行程規劃內開啟到站及落車提醒'),
                        ),
                      );
                    },
                icon: Icon(
                  Icons.notifications_outlined,
                  size: 20,
                  color: colors.textSecondary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                _heroCountdownValue(first),
                key: const Key('stop_eta_hero_minutes'),
                style: TextStyle(
                  fontSize: 48,
                  fontWeight: FontWeight.w800,
                  height: 1.05,
                  color: colors.textPrimary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              if (_heroCountdownUnit(first).isNotEmpty) ...[
                const SizedBox(width: 8),
                Text(
                  _heroCountdownUnit(first),
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: colors.textSecondary,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 10,
            runSpacing: 4,
            children: [
              if (first.etaTime != null)
                Text(
                  '預計 ${_formatClockHm(first.etaTime)} 到站',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: colors.textSecondary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              if (first.platform != null)
                Text(
                  '${first.platform} 號月台',
                  style: TextStyle(
                    fontSize: 13,
                    color: colors.textMuted,
                  ),
                ),
              if (first.trainLength != null)
                Text(
                  '${first.trainLength} 卡列車',
                  style: TextStyle(
                    fontSize: 13,
                    color: colors.textMuted,
                  ),
                ),
            ],
          ),
          if (destZh.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              '往 $destZh',
              maxLines: HopHkTheme.isLargeText(context) ? null : 1,
              overflow: HopHkTheme.isLargeText(context)
                  ? null
                  : TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                color: colors.textSecondary,
              ),
            ),
            if (first.destinationEn.isNotEmpty &&
                first.destinationEn != destZh)
              Text(
                first.destinationEn,
                maxLines: HopHkTheme.isLargeText(context) ? null : 1,
                overflow: HopHkTheme.isLargeText(context)
                    ? null
                    : TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: colors.textMuted,
                ),
              ),
          ],
          if (minutesSummary.isNotEmpty) ...[
            const SizedBox(height: 10),
            Divider(height: 1, color: colors.cardBorder),
            const SizedBox(height: 8),
            Text(
              '$minutesSummary 分',
              key: const Key('stop_eta_multi_minutes'),
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: colors.accentTeal,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSubsequentEntryRow(
    int idx,
    EtaEntry entry,
    bool parentStale,
    HopHkColors colors,
  ) {
    final entryStatus = parentStale
        ? EtaStatus.stale
        : (entry.isScheduled ? EtaStatus.scheduled : EtaStatus.live);
    final destText = entry.destinationZh.isNotEmpty
        ? entry.destinationZh
        : entry.destinationEn;
    final mins = _minutesUntil(entry);
    final countdownText =
        mins != null ? (mins == 0 ? '即將到站' : '$mins 分鐘') : entry.formattedCountdown;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: colors.cardSurface,
        borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
        border: Border.all(color: colors.cardBorder),
      ),
      child: Row(
        children: [
          CircleAvatar(
            radius: 13,
            backgroundColor: colors.etaStaleBg,
            child: Text(
              '$idx',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: colors.textPrimary,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  destText.isNotEmpty ? '往 $destText' : '下一班次',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: colors.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Wrap(
                  spacing: 8,
                  runSpacing: 2,
                  children: [
                    if (entry.etaTime != null)
                      Text(
                        '預計 ${_formatClockHm(entry.etaTime)}',
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.textMuted,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    if (entry.platform != null)
                      Text(
                        '${entry.platform} 號月台',
                        style: TextStyle(fontSize: 12, color: colors.textMuted),
                      ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          EtaStatusChip(status: entryStatus),
          const SizedBox(width: 8),
          Text(
            countdownText,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w800,
              color: colors.textPrimary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFirstLastCard(HopHkColors colors) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.cardSurface,
        borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
        border: Border.all(color: colors.cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '首班及末班車時間',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: colors.textPrimary,
            ),
          ),
          const SizedBox(height: 8),
          ...widget.firstLast.map(
            (fl) => Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    _dayTypeLabelZh(fl.dayType),
                    style: TextStyle(
                      fontSize: 13,
                      color: colors.textSecondary,
                    ),
                  ),
                  Text(
                    '${fl.firstTime} – ${fl.lastTime}',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: colors.textPrimary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
