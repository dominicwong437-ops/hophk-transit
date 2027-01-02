import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../data/app_preferences.dart';
import '../data/models.dart';
import '../data/transit_repository.dart';
import '../disruptions/disruption_coordinator.dart';
import '../disruptions/disruption_models.dart';
import '../eta/eta_coordinator.dart';
import '../eta/eta_models.dart';
import '../service/service_status_resolver.dart';
import 'route_detail_screen.dart';
import 'theme/hophk_theme.dart';
import 'timeline_formatters.dart';
import 'widgets/operator_badge.dart';
import 'widgets/ui_state_views.dart';

/// Page 7: Favourites tab (`收藏`).
///
/// - Pinned routes & pinned stops with official HK operator/MTR color badges
///   and real [ServiceStatusIndicator] resolved via [ServiceStatusResolver]
///   (zero hardcoded `normal` status or redundant status prose).
/// - Full Light & Dark Mode via [HopHkColors.of].
class FavouritesTabScreen extends StatefulWidget {
  const FavouritesTabScreen({
    super.key,
    required this.repository,
    required this.etaCoordinator,
    required this.onOpenPlanner,
    this.onOpenSettings,
    this.disruptionCoordinator,
    this.nowFn,
  });

  final TransitRepository repository;
  final EtaCoordinator etaCoordinator;
  final VoidCallback onOpenPlanner;
  final VoidCallback? onOpenSettings;
  final DisruptionCoordinator? disruptionCoordinator;
  final DateTime Function()? nowFn;

  @override
  State<FavouritesTabScreen> createState() => _FavouritesTabScreenState();
}

class _FavouritesTabScreenState extends State<FavouritesTabScreen> {
  String _loadedRouteKey = '';
  Map<String, ({List<FirstLastInfo> firstLast, List<FrequencyInfo> frequencies})>
      _schedules = const {};
  final Map<String, String> _inlineEtaLabels = {};
  final Set<String> _loadingEtaUids = {};

  DateTime _now() => (widget.nowFn ?? DateTime.now)();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final prefs = AppPreferencesScope.maybeOf(context);
    _syncSchedules(prefs?.favouriteRoutes ?? const []);
  }

  @override
  void didUpdateWidget(covariant FavouritesTabScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repository != widget.repository) {
      _loadedRouteKey = '';
      final prefs = AppPreferencesScope.maybeOf(context);
      _syncSchedules(prefs?.favouriteRoutes ?? const []);
    }
  }

  void _syncSchedules(List<FavouriteRoute> routes) {
    final uids = routes.map((r) => r.routeUid).toSet().toList()..sort();
    final key = uids.join('|');
    if (key == _loadedRouteKey) return;
    _loadedRouteKey = key;
    if (uids.isEmpty) {
      _schedules = const {};
      return;
    }
    unawaited(_loadSchedules(uids, key));
  }

  Future<void> _loadSchedules(List<String> uids, String expectedKey) async {
    try {
      final fetched = await widget.repository.getScheduleSummariesForRoutes(uids);
      if (!mounted || _loadedRouteKey != expectedKey) return;
      setState(() => _schedules = fetched);
    } catch (_) {
      // Gracefully keep grey/noSchedule when a fake/legacy repository does not
      // implement the batched schedule query.
    }
  }

  Future<void> _fetchInlineEta(FavouriteRoute route) async {
    if (_loadingEtaUids.contains(route.routeUid)) return;
    setState(() => _loadingEtaUids.add(route.routeUid));
    try {
      final detail = await widget.repository.getRouteDetail(route.routeUid);
      if (!mounted) return;
      if (detail == null || detail.stops.isEmpty) {
        setState(() {
          _loadingEtaUids.remove(route.routeUid);
          _inlineEtaLabels[route.routeUid] = '暫無';
        });
        return;
      }
      final firstStop = detail.stops.first.stop;
      final query = EtaQuery(
        operatorCode: route.operatorCode,
        routeCode: route.routeCode,
        bound: detail.route.bound,
        stopCode: firstStop.stopCode,
        stopUid: firstStop.stopUid,
        svcType: detail.route.svcType,
        hasEta: true,
        seq: detail.stops.first.seq,
      );
      final res = await widget.etaCoordinator.fetchEta(query);
      if (!mounted) return;
      final mins = res.entries
          .take(2)
          .map((e) => e.minutes)
          .whereType<int>()
          .where((m) => m >= 0)
          .toList(growable: false);
      setState(() {
        _loadingEtaUids.remove(route.routeUid);
        _inlineEtaLabels[route.routeUid] =
            (res.status == EtaStatus.live && mins.isNotEmpty)
                ? formatDepartures(mins)
                : '暫無';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loadingEtaUids.remove(route.routeUid);
        _inlineEtaLabels[route.routeUid] = '暫無';
      });
    }
  }

  static String _modeForOperator(String operatorCode) {
    final op = operatorCode.trim().toUpperCase();
    if (op == 'FERRY') return 'ferry';
    if (op == 'MTR') return 'mtr';
    if (op == 'AEL') return 'ael';
    if (op == 'LRT') return 'lrt';
    if (op == 'TRAM') return 'tram';
    if (op == 'GMB') return 'gmb';
    return 'bus';
  }

  ({ServiceStatusTone tone, String copy, List<TrafficIncident> incidents})
      _resolveStopStatus(FavouriteStop stop, DateTime now) {
    final op = stop.operatorCode.trim().toUpperCase();
    final coord = widget.disruptionCoordinator;
    final active = coord != null
        ? coord.currentSnapshot
            .activeAt(widget.nowFn != null ? now.toUtc() : coord.currentNow)
        : const <TrafficIncident>[];
    final nameZh = stop.nameZh.trim();
    final matching = active.where((inc) {
      if (op == 'MTR' || op == 'AEL' || op == 'LRT') {
        if (!inc.isRail) return false;
        if (nameZh.isNotEmpty &&
            (inc.titleCn.contains(nameZh) || inc.contentCn.contains(nameZh))) {
          return true;
        }
      }
      return false;
    }).toList(growable: false);
    if (matching.isNotEmpty) {
      final dis = ServiceStatusResolver.resolveDisruption(matching);
      final tone = deriveServiceStatusTone(ServicePhase.running, dis.level);
      return (
        tone: tone,
        copy: dis.reasonLabel ?? '班次延誤',
        incidents: matching,
      );
    }
    return (tone: ServiceStatusTone.grey, copy: '暫無班次資料', incidents: const []);
  }

  void _showStatusSheet({
    required String title,
    required ServiceStatusTone tone,
    required String statusText,
    required List<TrafficIncident> incidents,
    Widget? leading,
  }) {
    final colors = HopHkColors.of(context);
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: colors.cardSurface,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (leading != null) ...[
                    leading,
                    const SizedBox(width: 10),
                  ],
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: colors.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  ServiceStatusIndicator(tone: tone),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                statusText.isNotEmpty ? statusText : '暫無班次資料',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: colors.textSecondary,
                ),
              ),
              for (final inc in incidents.take(3)) ...[
                const SizedBox(height: 8),
                Text(
                  inc.titleCn.trim().isNotEmpty
                      ? inc.titleCn.trim()
                      : (inc.contentCn.trim().isNotEmpty
                          ? inc.contentCn.trim()
                          : inc.titleEn),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, color: colors.textPrimary),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final prefs = AppPreferencesScope.maybeOf(context);
    final favRoutes = prefs?.favouriteRoutes ?? const [];
    final favStops = prefs?.favouriteStops ?? const [];
    final now = _now();

    return Scaffold(
      backgroundColor: colors.surfaceBg,
      appBar: AppBar(
        backgroundColor: colors.cardSurface,
        foregroundColor: colors.textPrimary,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        title: Text(
          '收藏',
          style: TextStyle(
            fontWeight: FontWeight.w700,
            color: colors.textPrimary,
          ),
        ),
        actions: [
          if (widget.onOpenSettings != null)
            IconButton(
              key: const Key('favourites_settings_button'),
              tooltip: '設定',
              onPressed: widget.onOpenSettings,
              icon: Icon(Icons.settings_outlined, color: colors.textSecondary),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 108),
        children: [
          if (favRoutes.isEmpty && favStops.isEmpty)
            const HopHkEmptyView(
              icon: Icons.star_outline_rounded,
              title: '暫無收藏',
              subtitle: '點選路線或車站的星號即可加入收藏',
            ),
          if (favRoutes.isNotEmpty) ...[
            Text(
              '已收藏路線',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: colors.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            for (final r in favRoutes)
              Builder(
                builder: (ctx) {
                  final summary = _schedules[r.routeUid];
                  final incidents =
                      widget.disruptionCoordinator?.incidentsForRoute(
                            r.operatorCode,
                            r.routeCode,
                            atTime: widget.nowFn != null ? now : null,
                          ) ??
                          const <TrafficIncident>[];
                  final status = ServiceStatusResolver.resolve(
                    routeUid: r.routeUid,
                    mode: _modeForOperator(r.operatorCode),
                    referenceTime: now,
                    firstLastRows: summary?.firstLast ?? const [],
                    frequencies: summary?.frequencies ?? const [],
                    incidents: incidents,
                  );
                  final loadingEta = _loadingEtaUids.contains(r.routeUid);
                  final etaLabel = _inlineEtaLabels[r.routeUid];
                  final destText = stripConcessionParenthetical(
                    r.destZh.isNotEmpty ? r.destZh : r.destEn,
                  );
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Material(
                      key: Key('fav_route_${r.routeUid}'),
                      color: colors.cardSurface,
                      borderRadius:
                          BorderRadius.circular(HopHkTheme.radiusCard),
                      child: Container(
                        decoration: BoxDecoration(
                          borderRadius:
                              BorderRadius.circular(HopHkTheme.radiusCard),
                          border: Border.all(color: colors.cardBorder),
                        ),
                        child: ListTile(
                          shape: RoundedRectangleBorder(
                            borderRadius:
                                BorderRadius.circular(HopHkTheme.radiusCard),
                          ),
                          leading: OperatorRouteBadge(
                            operatorCode: r.operatorCode,
                            routeCode: r.routeCode,
                            compact: true,
                          ),
                          title: Text(
                            '往 $destText',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.w600,
                              color: colors.textPrimary,
                            ),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              InkWell(
                                key: Key('fav_route_status_${r.routeUid}'),
                                borderRadius: BorderRadius.circular(14),
                                onTap: () => _showStatusSheet(
                                  title: '往 $destText',
                                  tone: status.tone,
                                  statusText: status.copy,
                                  incidents: incidents,
                                  leading: OperatorRouteBadge(
                                    operatorCode: r.operatorCode,
                                    routeCode: r.routeCode,
                                    compact: true,
                                  ),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.all(6),
                                  child: ServiceStatusIndicator(
                                    tone: status.tone,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 2),
                              InkWell(
                                key: Key('fav_route_eta_${r.routeUid}'),
                                borderRadius: BorderRadius.circular(8),
                                onTap: loadingEta
                                    ? null
                                    : () => unawaited(_fetchInlineEta(r)),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 4,
                                  ),
                                  child: loadingEta
                                      ? const SizedBox(
                                          width: 14,
                                          height: 14,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        )
                                      : Text(
                                          etaLabel ?? '班次',
                                          style: TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            color: etaLabel != null &&
                                                    etaLabel != '暫無'
                                                ? colors.etaLiveFg
                                                : colors.textSecondary,
                                          ),
                                        ),
                                ),
                              ),
                            ],
                          ),
                          onTap: () => Navigator.of(ctx).push(
                            MaterialPageRoute<void>(
                              builder: (_) => RouteDetailScreen(
                                initialRouteUid: r.routeUid,
                                repository: widget.repository,
                                etaCoordinator: widget.etaCoordinator,
                                disruptionCoordinator:
                                    widget.disruptionCoordinator,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
          ],
          if (favStops.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              '已收藏車站',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: colors.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            for (final s in favStops)
              Builder(
                builder: (_) {
                  final stopStatus = _resolveStopStatus(s, now);
                  final stopTitle = stripConcessionParenthetical(
                    s.nameZh.isNotEmpty ? s.nameZh : s.nameEn,
                  );
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Material(
                      key: Key('fav_stop_${s.stopUid}'),
                      color: colors.cardSurface,
                      borderRadius:
                          BorderRadius.circular(HopHkTheme.radiusCard),
                      child: Container(
                        decoration: BoxDecoration(
                          borderRadius:
                              BorderRadius.circular(HopHkTheme.radiusCard),
                          border: Border.all(color: colors.cardBorder),
                        ),
                        child: ListTile(
                          shape: RoundedRectangleBorder(
                            borderRadius:
                                BorderRadius.circular(HopHkTheme.radiusCard),
                          ),
                          leading: CircleAvatar(
                            radius: 16,
                            backgroundColor:
                                HopHkTheme.operatorColor(s.operatorCode),
                            child: const Icon(
                              Icons.directions_bus_outlined,
                              size: 16,
                              color: Colors.white,
                            ),
                          ),
                          title: Text(
                            stopTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.w600,
                              color: colors.textPrimary,
                            ),
                          ),
                          subtitle: Text(
                            s.nameEn.isNotEmpty && s.nameEn != s.nameZh
                                ? stripConcessionParenthetical(s.nameEn)
                                : s.operatorCode,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: colors.textSecondary,
                            ),
                          ),
                          trailing: InkWell(
                            key: Key('fav_stop_status_${s.stopUid}'),
                            borderRadius: BorderRadius.circular(14),
                            onTap: () => _showStatusSheet(
                              title: stopTitle,
                              tone: stopStatus.tone,
                              statusText: stopStatus.copy,
                              incidents: stopStatus.incidents,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(6),
                              child: ServiceStatusIndicator(
                                tone: stopStatus.tone,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
          ],
        ],
      ),
    );
  }
}
