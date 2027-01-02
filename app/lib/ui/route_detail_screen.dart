import 'dart:async';

import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

import '../data/app_preferences.dart';
import '../data/models.dart';
import '../data/transit_repository.dart';
import '../disruptions/disruption_coordinator.dart';
import '../disruptions/disruption_models.dart';
import '../eta/eta_coordinator.dart';
import '../eta/eta_models.dart';
import '../eta/tram_ferry_mappings.dart';
import '../map/location_provider.dart';
import '../map/offline_map_manager.dart';
import '../map/offline_ped_graph_manager.dart';
import '../map/route_shape.dart';
import '../places/smart_search_utils.dart';
import '../routing/disruption_overlay.dart';
import 'route_service_status.dart';
import 'theme/hophk_theme.dart';
import 'timeline_formatters.dart';
import 'widgets/bbi_query_sheet.dart';
import 'widgets/operator_badge.dart';
import 'widgets/route_shape_map_card.dart';
import 'widgets/route_timetable_view.dart';
import 'widgets/ui_state_views.dart';

/// Returns `true` when [route] represents a circular transit service.
bool isCircularRoute(TransitRoute route) {
  final b = route.bound.trim().toUpperCase();
  if (b == 'C') return true;
  final combined =
      '${route.origZh} ${route.destZh} ${route.origEn} ${route.destEn}'
          .toLowerCase();
  return combined.contains('循環') || combined.contains('circular');
}

/// Resolves the accurate destination header text for [route] after direction
/// toggles, guarding against upstream/DB pairs where both `O` and `I` bounds
/// store identical `dest_zh`/`dest_en` (e.g. `CTB:B3A`, `KMB+CTB`, `TRAM`,
/// `FERRY`, `LRTFeeder`).
///
/// Circular routes always return `'循環線'` with no fabricated destination.
String _normHeaderDestKey(String s) {
  final stripped = s.replaceAll(RegExp(r'[\(（][^\)）]*[\)）]'), '');
  return stripped.replaceAll(RegExp(r'\s+'), '').toLowerCase();
}

String resolveRouteHeaderDestination(
  TransitRoute route,
  List<TransitRoute> siblingDirections,
  List<RouteStopEntry> stops,
) {
  if (isCircularRoute(route)) return '循環線';
  final dest = stripConcessionParenthetical(
    route.destZh.isNotEmpty ? route.destZh : route.destEn,
  );
  final orig = stripConcessionParenthetical(
    route.origZh.isNotEmpty ? route.origZh : route.origEn,
  );
  final destKey = _normHeaderDestKey(dest);
  final origKey = _normHeaderDestKey(orig);
  final hasDuplicateSiblingDest = destKey.isNotEmpty &&
      siblingDirections.any((s) {
        if (s.routeUid == route.routeUid) return false;
        if (s.bound.toUpperCase() == route.bound.toUpperCase()) return false;
        final sDest = stripConcessionParenthetical(
          s.destZh.isNotEmpty ? s.destZh : s.destEn,
        );
        return _normHeaderDestKey(sDest) == destKey;
      });

  if (hasDuplicateSiblingDest) {
    final lastName = stops.isNotEmpty
        ? stripConcessionParenthetical(
            stops.last.stop.nameZh.isNotEmpty
                ? stops.last.stop.nameZh
                : stops.last.stop.nameEn,
          )
        : '';
    final lastKey = _normHeaderDestKey(lastName);
    if (orig.isNotEmpty && origKey != destKey) {
      if (lastName.isNotEmpty &&
          (lastName.contains(orig) || orig.contains(lastName))) {
        return orig;
      }
      if (lastName.isNotEmpty &&
          (lastName.contains(dest) || dest.contains(lastName))) {
        return dest;
      }
      if (stops.isEmpty && route.bound.toUpperCase() == 'I') {
        return orig;
      }
    }
    if (lastName.isNotEmpty && lastKey != destKey) {
      return lastName;
    }
  }

  if (dest.isNotEmpty) return dest;
  if (stops.isNotEmpty) {
    return stripConcessionParenthetical(
      stops.last.stop.nameZh.isNotEmpty
          ? stops.last.stop.nameZh
          : stops.last.stop.nameEn,
    );
  }
  return orig;
}

/// Formats a single [EtaResult] concisely for inline per-stop display.
/// Returns `null` when no arrival entries exist.
String? formatInlineStopEta(EtaResult? result) {
  if (result == null || !result.hasArrivals) return null;
  final labels = <String>[];
  for (final e in result.entries.take(3)) {
    final m = e.minutes;
    if (m == null) continue;
    labels.add(m <= 0 ? '即將' : '$m');
  }
  if (labels.isEmpty) return null;
  if (labels.length == 1 && labels.first == '即將') return '即將';
  return '${labels.join(' · ')} 分';
}

/// Single Unified Route Detail Page (BATCH B).
///
/// Consolidates search, planner, home nearby-departures, nearby map, and
/// favourites entries onto ONE unified page type with:
/// - Header: back chevron, official operator/MTR line pill (GMB prefix
///   stripped display-only) + `往 XX` (or circular icon + `循環線`),
///   favourite star ONLY.
/// - Status bar: `ServiceStatusIndicator` pure dot + Semantics + Tooltip and
///   dynamic `營運日` copy (NO buttons under the status bar).
/// - `RouteShapeMapCard` (forced LIGHT basemap).
/// - Slim `全程車費` bar (`$X.X` or honest `車費未提供`), `往返切換`, and
///   neutral `轉乘優惠 ›` pill (`BbiQuerySheet`).
/// - Per-stop section fares + single amber `分段收費起點 · $X.X` divider.
/// - Inline per-stop ETA right on each stop row (`X · Y 分` or honest
///   `班次未提供`; zero navigation to a separate stop ETA page).
class RouteDetailScreen extends StatefulWidget {
  const RouteDetailScreen({
    super.key,
    required this.initialRouteUid,
    required this.repository,
    required this.etaCoordinator,
    this.entrySource = RouteDetailEntrySource.searchRoute,
    this.selectedStopUid,
    this.estimatedBoardTime,
    this.boardingStopUid,
    this.alightingStopUid,
    this.disruptionTone,
    this.disruptionCoordinator,
    this.disruptionSnapshot,
    this.boardingStopEtaCount,
    this.precedingStopsMaxEtaCount,
    this.nowFn,
    this.initialDetail,
    this.initialRouteShape,
    this.offlineMapManager,
    this.offlinePedGraphManager,
    this.locationProvider,
    this.onSetPlannerOrigin,
    this.onSetPlannerDestination,
    this.bbiEntries,
  });

  final String initialRouteUid;
  final TransitRepository repository;
  final EtaCoordinator etaCoordinator;
  final RouteDetailEntrySource entrySource;
  final String? selectedStopUid;
  final DateTime? estimatedBoardTime;
  final String? boardingStopUid;
  final String? alightingStopUid;
  final ServiceStatusTone? disruptionTone;
  final DisruptionCoordinator? disruptionCoordinator;
  final DisruptionSnapshot? disruptionSnapshot;
  final int? boardingStopEtaCount;
  final int? precedingStopsMaxEtaCount;
  final DateTime Function()? nowFn;
  final RouteDetail? initialDetail;
  final RouteShape? initialRouteShape;
  final OfflineMapManager? offlineMapManager;
  final OfflinePedGraphManager? offlinePedGraphManager;
  final LocationProvider? locationProvider;
  final ValueChanged<TransitStop>? onSetPlannerOrigin;
  final ValueChanged<TransitStop>? onSetPlannerDestination;

  /// Optional BBI fixture injection for tests/previews. When `null` (production
  /// default), [BbiQuerySheet] loads live `bbi_rule` rows asynchronously from
  /// [repository].
  final List<BbiQueryEntry>? bbiEntries;

  @override
  State<RouteDetailScreen> createState() => _RouteDetailScreenState();
}

class _RouteDetailScreenState extends State<RouteDetailScreen>
    with WidgetsBindingObserver {
  static const Duration kEtaAutoRefreshInterval = Duration(seconds: 60);
  static const int kInitialEtaWindowSize = 12;

  late String _currentRouteUid;
  RouteDetail? _detail;
  RouteShape? _routeShape;
  int? _selectedStopSeq;
  String? _pendingHeaderDest;
  bool _showTimetable = false;
  String? _selectedTimetableDayType;
  bool _loading = true;
  String? _error;

  int _etaGeneration = 0;
  final Map<String, EtaResult> _stopEtas = <String, EtaResult>{};
  final Set<String> _loadingEtas = <String>{};
  final Set<String> _etaWindowStopUids = <String>{};
  Timer? _etaRefreshTimer;
  bool _etaRefreshInFlight = false;
  bool _isForeground = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _currentRouteUid = widget.initialRouteUid;
    final initialRef = widget.entrySource == RouteDetailEntrySource.planRoute &&
            widget.estimatedBoardTime != null
        ? widget.estimatedBoardTime!
        : (widget.nowFn?.call() ?? DateTime.now());
    _selectedTimetableDayType = resolveDayTypeForDate(initialRef);
    if (widget.initialDetail != null) {
      _detail = widget.initialDetail;
      _routeShape = widget.initialRouteShape ??
          resolveRouteShapeOrFallback(
            loaded: null,
            routeUid: _currentRouteUid,
            stopPoints: widget.initialDetail!.stops
                .map((e) => LatLng(e.stop.lat, e.stop.lon))
                .toList(growable: false),
          );
      _applyInitialSelectedStop(widget.initialDetail!);
      _loading = false;
      _fetchEtasForStops(widget.initialDetail!);
    } else {
      _load();
    }
    _startEtaRefreshTimer();
  }

  @override
  void dispose() {
    _stopEtaRefreshTimer();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    _isForeground = active;
    if (active) {
      _startEtaRefreshTimer();
    } else {
      _stopEtaRefreshTimer();
    }
  }

  void _startEtaRefreshTimer() {
    if (!_isForeground || _etaRefreshTimer != null) return;
    _etaRefreshTimer = Timer.periodic(kEtaAutoRefreshInterval, (_) {
      final detail = _detail;
      if (!mounted || !_isForeground || detail == null) return;
      if (_etaRefreshInFlight || _loadingEtas.isNotEmpty) return;
      unawaited(_runGuardedEtaRefresh(detail, resetNonWindow: false));
    });
  }

  Future<void> _runGuardedEtaRefresh(
    RouteDetail detail, {
    required bool resetNonWindow,
    bool fetchAllStops = false,
  }) async {
    if (_etaRefreshInFlight) return;
    _etaRefreshInFlight = true;
    final gen = _etaGeneration;
    try {
      await _fetchEtasForStops(
        detail,
        gen: gen,
        resetNonWindow: resetNonWindow,
        fetchAllStops: fetchAllStops,
      );
    } finally {
      if (mounted && gen == _etaGeneration) {
        setState(() => _etaRefreshInFlight = false);
      } else {
        _etaRefreshInFlight = false;
      }
    }
  }

  /// Manual single-button refresh (Batch K Item 2): reloads ETA for ALL
  /// ETA-capable stops on the route (not only the initial 12-stop window),
  /// while preserving generation and 60s auto-refresh overlap guards.
  Future<void> _refreshAllEtas() async {
    final detail = _detail;
    if (!mounted || detail == null) return;
    if (_etaRefreshInFlight) return;
    setState(() {});
    await _runGuardedEtaRefresh(
      detail,
      resetNonWindow: false,
      fetchAllStops: true,
    );
  }

  void _stopEtaRefreshTimer() {
    _etaRefreshTimer?.cancel();
    _etaRefreshTimer = null;
  }

  void _applyInitialSelectedStop(RouteDetail detail) {
    final targetUid = widget.selectedStopUid;
    if (targetUid == null || targetUid.isEmpty) return;
    for (final entry in detail.stops) {
      if (entry.stop.stopUid == targetUid) {
        _selectedStopSeq = entry.seq;
        break;
      }
    }
  }

  Future<void> _load() async {
    final gen = ++_etaGeneration;
    setState(() {
      _loading = true;
      _error = null;
      _stopEtas.clear();
      _loadingEtas.clear();
      _etaWindowStopUids.clear();
    });
    try {
      final detail = await widget.repository.getRouteDetail(_currentRouteUid);
      RouteShape? resolvedShape;
      if (detail != null) {
        final loadedShape =
            await widget.repository.loadRouteShape(_currentRouteUid);
        final stopPoints = detail.stops
            .map((e) => LatLng(e.stop.lat, e.stop.lon))
            .toList(growable: false);
        resolvedShape = resolveRouteShapeOrFallback(
          loaded: loadedShape,
          routeUid: _currentRouteUid,
          stopPoints: stopPoints,
        );
      }
      if (!mounted || gen != _etaGeneration) return;
      setState(() {
        _detail = detail;
        _routeShape = resolvedShape;
        _pendingHeaderDest = null;
        if (detail != null && _selectedStopSeq == null) {
          _applyInitialSelectedStop(detail);
        }
        _loading = false;
        if (detail == null) {
          _error = '找不到此路線資料';
        }
      });
      if (detail != null) {
        _fetchEtasForStops(detail);
      }
    } catch (e) {
      if (!mounted || gen != _etaGeneration) return;
      setState(() {
        _error = '載入路線失敗：$e';
        _pendingHeaderDest = null;
        _loading = false;
      });
    }
  }

  bool _stopSupportsEta(TransitRoute route, RouteStopEntry entry) {
    final op = route.operatorCode;
    final stop = entry.stop;
    return op == 'TRAM'
        ? isTramEtaSupported(stop.stopCode)
        : op == 'FERRY'
            ? isFerryEtaSupported(
                route.routeCode,
                route.bound,
                stopCode: stop.stopCode,
              )
            : (entry.hasEta && route.supportsLiveEta);
  }

  Future<void> _fetchSingleStopEta(
    TransitRoute route,
    RouteStopEntry entry,
    int gen,
  ) async {
    final stop = entry.stop;
    if (!_stopSupportsEta(route, entry)) return;
    if (_loadingEtas.contains(stop.stopUid)) return;
    setState(() {
      _loadingEtas.add(stop.stopUid);
    });
    try {
      final result = await widget.etaCoordinator.fetchEta(
        EtaQuery(
          operatorCode: route.operatorCode,
          routeCode: route.routeCode,
          bound: route.bound,
          stopCode: stop.stopCode,
          stopUid: stop.stopUid,
          svcType: route.svcType,
          hasEta: entry.hasEta,
          seq: entry.seq,
          origEn: route.origEn,
          destEn: route.destEn,
          origZh: route.origZh,
          destZh: route.destZh,
        ),
      );
      if (!mounted || gen != _etaGeneration) return;
      setState(() {
        _stopEtas[stop.stopUid] = result;
        _loadingEtas.remove(stop.stopUid);
      });
    } catch (_) {
      if (!mounted || gen != _etaGeneration) return;
      setState(() {
        _loadingEtas.remove(stop.stopUid);
      });
    }
  }

  Future<void> _fetchEtasForStops(
    RouteDetail detail, {
    int? gen,
    bool resetNonWindow = false,
    bool fetchAllStops = false,
  }) async {
    final effectiveGen = gen ?? _etaGeneration;
    final route = detail.route;
    final capable = <RouteStopEntry>[
      for (final entry in detail.stops)
        if (_stopSupportsEta(route, entry)) entry,
    ];
    if (capable.isEmpty) return;

    final List<RouteStopEntry> targets;
    if (fetchAllStops) {
      targets = capable;
    } else {
      // Locate center stop index (selected or boarding stop, else index 0).
      var centerIdx = 0;
      for (var i = 0; i < capable.length; i++) {
        final entry = capable[i];
        if (entry.seq == _selectedStopSeq ||
            entry.stop.stopUid == widget.selectedStopUid ||
            entry.stop.stopUid == widget.boardingStopUid) {
          centerIdx = i;
          break;
        }
      }

      const windowSize = kInitialEtaWindowSize;
      final half = windowSize ~/ 2;
      var start = centerIdx - half;
      var end = start + windowSize;
      if (start < 0) {
        start = 0;
        end = windowSize < capable.length ? windowSize : capable.length;
      } else if (end > capable.length) {
        end = capable.length;
        start = end - windowSize;
        if (start < 0) start = 0;
      }
      targets = capable.sublist(start, end);
    }

    final targetUids = {for (final entry in targets) entry.stop.stopUid};
    if (resetNonWindow && !fetchAllStops && mounted && effectiveGen == _etaGeneration) {
      setState(() {
        _etaWindowStopUids
          ..clear()
          ..addAll(targetUids);
        _stopEtas.removeWhere((uid, _) => !targetUids.contains(uid));
      });
    } else {
      _etaWindowStopUids.addAll(targetUids);
    }

    await Future.wait([
      for (final entry in targets)
        _fetchSingleStopEta(route, entry, effectiveGen),
    ]);
  }

  void _switchDirection(TransitRoute targetSibling) {
    if (targetSibling.routeUid == _currentRouteUid) return;
    final siblings = _detail?.siblingDirections ?? const [];
    final nextDest = resolveRouteHeaderDestination(
      targetSibling,
      siblings,
      const [],
    );
    setState(() {
      _currentRouteUid = targetSibling.routeUid;
      _selectedStopSeq = null;
      _pendingHeaderDest = nextDest;
    });
    _load();
  }

  Color _routeAccentColor(TransitRoute route) {
    if (route.operatorCode.toUpperCase() == 'MTR') {
      return HopHkTheme.mtrLineColor(route.routeCode);
    }
    return HopHkTheme.operatorColor(route.operatorCode);
  }

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final detail = _detail;
    final prefs = AppPreferencesScope.maybeOf(context);
    final route = detail?.route;
    final isFav =
        route != null && (prefs?.isFavouriteRoute(route.routeUid) ?? false);
    final circular = route != null && isCircularRoute(route);
    final headerDest = _pendingHeaderDest ??
        (route == null
            ? ''
            : resolveRouteHeaderDestination(
                route,
                detail?.siblingDirections ?? const [],
                detail?.stops ?? const [],
              ));

    return Scaffold(
      backgroundColor: colors.surfaceBg,
      appBar: AppBar(
        backgroundColor: colors.cardSurface,
        foregroundColor: colors.textPrimary,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        titleSpacing: 0,
        title: route == null
            ? Text(
                '路線詳情',
                style: TextStyle(color: colors.textPrimary),
              )
            : Row(
                children: [
                  OperatorRouteBadge(
                    operatorCode: route.operatorCode,
                    routeCode: route.routeCode,
                    compact: true,
                  ),
                  const SizedBox(width: 10),
                  if (circular) ...[
                    Icon(
                      Icons.loop_rounded,
                      key: const Key('route_detail_circular_icon'),
                      size: 18,
                      color: colors.textPrimary,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        '循環線',
                        key: const Key('route_detail_header_dest'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: colors.textPrimary,
                        ),
                      ),
                    ),
                  ] else
                    Expanded(
                      child: Text(
                        '往 $headerDest',
                        key: const Key('route_detail_header_dest'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: colors.textPrimary,
                        ),
                      ),
                    ),
                ],
              ),
        actions: [
          IconButton(
            key: const Key('route_detail_refresh_eta_button'),
            tooltip: '重新整理班次',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
            onPressed: (route == null || _etaRefreshInFlight)
                ? null
                : _refreshAllEtas,
            icon: _etaRefreshInFlight
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: colors.textPrimary,
                    ),
                  )
                : Icon(
                    Icons.refresh_rounded,
                    size: 22,
                    color: route == null
                        ? colors.textMuted
                        : colors.textPrimary,
                  ),
          ),
          if (prefs != null && route != null)
            IconButton(
              key: const Key('route_detail_fav_button'),
              tooltip: isFav ? '取消收藏路線' : '收藏此路線',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
              onPressed: () => prefs.toggleFavouriteRoute(
                FavouriteRoute(
                  routeUid: route.routeUid,
                  operatorCode: route.operatorCode,
                  routeCode: route.routeCode,
                  destEn: route.destEn,
                  destZh: route.destZh,
                ),
              ),
              icon: Icon(
                isFav ? Icons.star_rounded : Icons.star_outline_rounded,
                color:
                    isFav ? const Color(0xFFF59E0B) : colors.textSecondary,
              ),
            ),
        ],
      ),
      body: _loading
          ? const HopHkLoadingView()
          : _error != null || detail == null
              ? HopHkErrorView(
                  message: _error ?? '路線資料暫時無法使用',
                  onRetry: _load,
                )
              : _buildBody(detail, colors),
    );
  }

  /// Resolves the active per-stop section fare in cents from [sectionFares],
  /// returning `null` when no explicit fare covers [seq].
  int? _fareForStopSeq(List<SectionFareInfo> sectionFares, int seq) {
    if (sectionFares.isEmpty) return null;
    int? best;
    for (final sf in sectionFares) {
      if (seq >= sf.fromSeq && seq <= sf.toSeq) {
        if (best == null || sf.fareFullCents < best) {
          best = sf.fareFullCents;
        }
      }
    }
    return best;
  }

  Widget _buildBody(RouteDetail detail, HopHkColors colors) {
    final route = detail.route;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final refTime = widget.entrySource == RouteDetailEntrySource.planRoute &&
            widget.estimatedBoardTime != null
        ? widget.estimatedBoardTime!
        : (widget.nowFn?.call() ?? DateTime.now());

    // Resolve active disruption or special service arrangement for this route.
    final hasExplicitTime =
        (widget.entrySource == RouteDetailEntrySource.planRoute &&
                widget.estimatedBoardTime != null) ||
            widget.nowFn != null;
    final snap = widget.disruptionSnapshot;
    final activeIncidents = snap != null
        ? snap
            .activeAt(refTime.toUtc())
            .where((inc) => inc.isRail && inc.matchesRailLine(route.routeCode))
            .toList(growable: false)
        : (widget.disruptionCoordinator?.incidentsForRoute(
              route.operatorCode,
              route.routeCode,
              atTime: hasExplicitTime ? refTime : null,
            ) ??
            const <TrafficIncident>[]);
    final dis = ServiceStatusResolver.resolveDisruption(activeIncidents);
    ServiceStatusTone? effectiveDisruptionTone = widget.disruptionTone;
    String? specialArrangementLabel;
    if (effectiveDisruptionTone == null) {
      if (dis.level == ServiceDisruptionLevel.suspended) {
        effectiveDisruptionTone = ServiceStatusTone.red;
      } else if (dis.level == ServiceDisruptionLevel.delayed ||
          dis.level == ServiceDisruptionLevel.notice) {
        effectiveDisruptionTone = ServiceStatusTone.amber;
        if (dis.level == ServiceDisruptionLevel.notice) {
          specialArrangementLabel = '特別服務安排';
        }
      }
    }
    final matchingIncidents = List<TrafficIncident>.from(activeIncidents);

    // Bug 1 (Scenario 3): use planner-passed ETA counts when provided, else
    // derive them live from loaded _stopEtas for boarding & preceding stops.
    int? effectiveBoardingEtaCount = widget.boardingStopEtaCount;
    int? effectivePrecedingMaxEtaCount = widget.precedingStopsMaxEtaCount;
    var isTerminusBoarding = false;
    if (widget.entrySource == RouteDetailEntrySource.planRoute &&
        widget.boardingStopUid != null &&
        detail.stops.isNotEmpty) {
      final boardIdx = detail.stops.indexWhere(
        (s) => s.stop.stopUid == widget.boardingStopUid,
      );
      if (boardIdx == 0) {
        isTerminusBoarding = true;
      }
      if (effectiveBoardingEtaCount == null && boardIdx >= 0) {
        final boardEta = _stopEtas[widget.boardingStopUid!];
        if (boardEta != null && boardEta.status == EtaStatus.live) {
          effectiveBoardingEtaCount = boardEta.entries.length;
        }
      }
      if (effectivePrecedingMaxEtaCount == null && boardIdx > 0) {
        int? maxPrev;
        for (var i = 0; i < boardIdx; i++) {
          final prevEta = _stopEtas[detail.stops[i].stop.stopUid];
          if (prevEta != null && prevEta.status == EtaStatus.live) {
            final c = prevEta.entries.length;
            if (maxPrev == null || c > maxPrev) maxPrev = c;
          }
        }
        effectivePrecedingMaxEtaCount = maxPrev;
      }
    }

    final hasActiveLiveEta = _stopEtas.values.any(
      (e) =>
          (e.status == EtaStatus.live || e.status == EtaStatus.scheduled) &&
          e.entries.isNotEmpty,
    );

    final status = computeRouteServiceStatus(
      routeUid: route.routeUid,
      entrySource: widget.entrySource,
      referenceTime: refTime,
      firstLastRows: detail.firstLast,
      frequencies: detail.frequencies,
      ferryVariants: detail.ferryVariants,
      mode: route.mode,
      disruptionTone: effectiveDisruptionTone,
      specialArrangementLabel: specialArrangementLabel,
      etaRouteUid: route.routeUid,
      etaDirection: route.bound,
      routeDirection: route.bound,
      boardingStopEtaCount: effectiveBoardingEtaCount,
      precedingStopsMaxEtaCount: effectivePrecedingMaxEtaCount,
      isTerminusBoarding: isTerminusBoarding,
      hasActiveLiveEta: hasActiveLiveEta,
    );

    final accentColor = _routeAccentColor(route);
    final sectionDividers = computeSectionFareDividers(detail.sectionFares);
    final rawFullFare = detail.maxFareCents ?? detail.minFareCents;
    final fullFareCents =
        (rawFullFare != null && rawFullFare > 0) ? rawFullFare : null;
    final hasAnySectionFares = detail.sectionFares.isNotEmpty;

    final listItems = <Widget>[];
    for (var i = 0; i < detail.stops.length; i++) {
      final entry = detail.stops[i];
      final dividerFare = sectionDividers[entry.seq];
      if (dividerFare != null) {
        listItems.add(_SectionFareDividerBar(
          key: Key('section_fare_divider_${entry.seq}'),
          fareCents: dividerFare,
        ));
      }
      final stopFareCents = hasAnySectionFares
          ? _fareForStopSeq(detail.sectionFares, entry.seq)
          : null;
      listItems.add(
        _buildStopTile(
          detail,
          entry,
          accentColor,
          colors,
          stopFareCents: stopFareCents,
          isFirst: i == 0,
          isLast: i == detail.stops.length - 1,
        ),
      );
    }

    final circular = isCircularRoute(route);
    final destText = resolveRouteHeaderDestination(
      route,
      detail.siblingDirections,
      detail.stops,
    );
    final infoBarBg =
        isDark ? const Color(0xFF0C2A45) : const Color(0xFFE0F2FE);
    final infoBarFg =
        isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0369A1);
    final infoBarBorder =
        isDark ? const Color(0xFF1E4976) : const Color(0xFFBAE6FD);

    // Next sibling direction for quick one-tap 往返切換.
    final nextSibling = detail.siblingDirections.length > 1
        ? detail.siblingDirections.firstWhere(
            (s) => s.routeUid != route.routeUid,
            orElse: () => detail.siblingDirections.first,
          )
        : null;

    return ListView(
      padding: const EdgeInsets.only(bottom: 28),
      children: [
        // Second line: 4-state indicator (dot-only) + dynamic service-day copy.
        // Tapping opens the status / special-arrangement detail sheet.
        Material(
          color: colors.cardSurface,
          child: InkWell(
            key: const Key('route_detail_status_row'),
            onTap: () => _showStatusDetailSheet(
              context,
              colors: colors,
              status: status,
              incidents: matchingIncidents,
              route: route,
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
              child: Row(
                children: [
                  ServiceStatusIndicator(
                    key: const Key('route_detail_status_indicator'),
                    tone: status.tone,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      status.copy.isNotEmpty
                          ? status.copy
                          : '${detail.stops.length} 站',
                      key: const Key('route_detail_status_copy'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: colors.textSecondary,
                      ),
                    ),
                  ),
                  if (matchingIncidents.isNotEmpty)
                    Icon(
                      Icons.info_outline_rounded,
                      key: const Key('route_detail_status_info_icon'),
                      size: 16,
                      color: colors.textMuted,
                    ),
                ],
              ),
            ),
          ),
        ),
        if (_routeShape != null)
          RouteShapeMapCard(
            key: ValueKey('${_routeShape!.routeUid}|${_routeShape!.sourceType}'),
            shape: _routeShape!,
            lineColor: accentColor,
            offlineMapManager: widget.offlineMapManager,
            stops: detail.stops,
            selectedStopSeq: _selectedStopSeq,
            onStopSelected: (seq) => setState(() => _selectedStopSeq = seq),
            locationProvider: widget.locationProvider,
            gpsEnabled:
                AppPreferencesScope.maybeOf(context)?.gpsEnabled ?? true,
            boardingStopUid: widget.boardingStopUid,
            alightingStopUid: widget.alightingStopUid,
            fullscreenTitle: circular
                ? '${stripGmbRegionPrefix(route.operatorCode, route.routeCode)} · 循環線'
                : '${stripGmbRegionPrefix(route.operatorCode, route.routeCode)} · 往 $destText',
          ),
        // Below map: slim 全程車費 bar + 往返切換 + neutral 轉乘優惠 › pill.
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                key: const Key('route_detail_full_fare_bar'),
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: infoBarBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: infoBarBorder),
                ),
                child: Row(
                  children: [
                    Text(
                      '全程車費',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: infoBarFg,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      fullFareCents != null
                          ? '\$${(fullFareCents / 100).toStringAsFixed(1)}'
                          : '車費未提供',
                      key: const Key('route_detail_full_fare_value'),
                      style: TextStyle(
                        fontSize: fullFareCents != null ? 15 : 13,
                        fontWeight: FontWeight.w800,
                        color: infoBarFg,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              Row(
                children: [
                  if (nextSibling != null && !circular) ...[
                    Expanded(
                      child: OutlinedButton.icon(
                        key: const Key('route_detail_reverse_btn'),
                        onPressed: () => _switchDirection(nextSibling),
                        icon: Icon(
                          Icons.swap_horiz_rounded,
                          size: 16,
                          color: colors.textPrimary,
                        ),
                        label: Text(
                          '往返切換',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: colors.textPrimary,
                          ),
                        ),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: colors.textPrimary,
                          side: BorderSide(color: colors.cardBorder),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 8,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius:
                                BorderRadius.circular(HopHkTheme.radiusChip),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const Key('route_detail_timetable_btn'),
                      onPressed: () =>
                          setState(() => _showTimetable = !_showTimetable),
                      icon: Icon(
                        Icons.schedule_rounded,
                        size: 15,
                        color: _showTimetable
                            ? colors.selectedFg
                            : colors.textSecondary,
                      ),
                      label: Text(
                        _showTimetable ? '返回站點' : '時間表',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: _showTimetable
                              ? colors.selectedFg
                              : colors.textPrimary,
                        ),
                      ),
                      style: OutlinedButton.styleFrom(
                        backgroundColor:
                            _showTimetable ? colors.selectedBg : null,
                        foregroundColor: _showTimetable
                            ? colors.selectedFg
                            : colors.textPrimary,
                        side: BorderSide(
                          color: _showTimetable
                              ? colors.selectedBg
                              : colors.cardBorder,
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 8,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius:
                              BorderRadius.circular(HopHkTheme.radiusChip),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: OutlinedButton(
                      key: const Key('route_detail_bbi_entry_btn'),
                      onPressed: () => BbiQuerySheet.show(
                        context,
                        routeCode: route.routeCode,
                        operatorCode: route.operatorCode,
                        entries: widget.bbiEntries ?? const [],
                        loadEntries: widget.bbiEntries != null
                            ? null
                            : () async => (await widget.repository
                                    .queryBbiForRoute(
                                  operatorCode: route.operatorCode,
                                  routeCode: route.routeCode,
                                  bound: route.bound,
                                ))
                                .entries,
                        offlineMapManager: widget.offlineMapManager,
                        offlinePedGraphManager: widget.offlinePedGraphManager,
                        onTapRoute: (entry) async {
                          final candidates = await widget.repository.searchRoutes(
                            query: entry.counterpartRouteCode,
                            limit: 30,
                          );
                          final opUp = entry.counterpartOperatorCode.trim().toUpperCase();
                          final codeUp = entry.counterpartRouteCode.trim().toUpperCase();
                          final destZh = entry.counterpartDestZh.trim();
                          TransitRoute? matched;
                          for (final c in candidates) {
                            if (c.routeCode.trim().toUpperCase() != codeUp) continue;
                            final cOp = c.operatorCode.trim().toUpperCase();
                            if (cOp != opUp && !cOp.contains(opUp) && !opUp.contains(cOp)) {
                              continue;
                            }
                            if (destZh.isNotEmpty &&
                                (c.destZh.contains(destZh) || destZh.contains(c.destZh))) {
                              matched = c;
                              break;
                            }
                            matched ??= c;
                          }
                          if (matched == null || !context.mounted) return;
                          Navigator.of(context).pop();
                          await Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => RouteDetailScreen(
                                initialRouteUid: matched!.routeUid,
                                repository: widget.repository,
                                etaCoordinator: widget.etaCoordinator,
                                offlineMapManager: widget.offlineMapManager,
                                offlinePedGraphManager: widget.offlinePedGraphManager,
                              ),
                            ),
                          );
                        },
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: colors.textPrimary,
                        side: BorderSide(color: colors.cardBorder),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 8,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius:
                              BorderRadius.circular(HopHkTheme.radiusChip),
                        ),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.confirmation_number_outlined,
                            size: 14,
                            color: colors.textSecondary,
                          ),
                          const SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              (widget.bbiEntries?.isNotEmpty ?? false)
                                  ? '轉乘 · ${widget.bbiEntries!.length}'
                                  : '轉乘優惠',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: colors.textPrimary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
          child: _showTimetable
              ? RouteTimetableView(
                  frequencies: detail.frequencies,
                  firstLast: detail.firstLast,
                  ferryVariants: detail.ferryVariants,
                  departures: detail.departures,
                  referenceTime: refTime,
                  selectedDayType: _selectedTimetableDayType,
                  onDayTypeChanged: (dt) =>
                      setState(() => _selectedTimetableDayType = dt),
                )
              : Column(
                  children: listItems,
                ),
        ),
      ],
    );
  }

  void _showStatusDetailSheet(
    BuildContext context, {
    required HopHkColors colors,
    required RouteServiceStatusResult status,
    required List<TrafficIncident> incidents,
    required TransitRoute route,
  }) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: colors.cardSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetCtx) {
        return SafeArea(
          child: Padding(
            key: const Key('route_detail_status_sheet'),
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
                    ServiceStatusIndicator(tone: status.tone),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        incidents.isNotEmpty ? '服務狀況及特別安排' : '服務時間與班次',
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
                if (status.copy.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    status.copy,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: colors.textSecondary,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                if (incidents.isEmpty)
                  Text(
                    '此路線目前未有特別交通安排或服務受阻通告。',
                    style: TextStyle(
                      fontSize: 13.5,
                      height: 1.5,
                      color: colors.textSecondary,
                    ),
                  )
                else
                  Flexible(
                    child: SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final inc in incidents) ...[
                            Container(
                              margin: const EdgeInsets.only(bottom: 10),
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
                                        : (inc.severity ==
                                                DisruptionSeverity.suspended
                                            ? '服務暫停'
                                            : '服務延誤'),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700,
                                      color: inc.severity ==
                                              DisruptionSeverity.suspended
                                          ? const Color(0xFFDC2626)
                                          : const Color(0xFFD97706),
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  if ((inc.titleCn.isNotEmpty
                                          ? inc.titleCn
                                          : inc.titleEn)
                                      .isNotEmpty)
                                    Text(
                                      inc.titleCn.isNotEmpty
                                          ? inc.titleCn
                                          : inc.titleEn,
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w700,
                                        color: colors.textPrimary,
                                      ),
                                    ),
                                  const SizedBox(height: 6),
                                  Text(
                                    inc.contentCn.isNotEmpty
                                        ? inc.contentCn
                                        : inc.contentEn,
                                    style: TextStyle(
                                      fontSize: 13,
                                      height: 1.5,
                                      color: colors.textSecondary,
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
      },
    );
  }

  Widget _buildStopTile(
    RouteDetail detail,
    RouteStopEntry entry,
    Color accentColor,
    HopHkColors colors, {
    int? stopFareCents,
    bool isFirst = false,
    bool isLast = false,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final stop = entry.stop;

    final isBoarding = widget.boardingStopUid != null &&
        stop.stopUid == widget.boardingStopUid;
    final isAlighting = widget.alightingStopUid != null &&
        stop.stopUid == widget.alightingStopUid;
    final isSelected = _selectedStopSeq == entry.seq;
    final prefs = AppPreferencesScope.maybeOf(context);
    final isFavStop = prefs?.isFavouriteStop(stop.stopUid) ?? false;

    final Color bgColor = isBoarding
        ? (isDark ? const Color(0xFF0A2E1A) : const Color(0xFFE6F4EA))
        : isAlighting
            ? (isDark ? const Color(0xFF28133D) : const Color(0xFFF3E8FF))
            : isSelected
                ? (isDark ? const Color(0xFF0D2B2A) : const Color(0xFFF0FDFA))
                : colors.cardSurface;
    final Color dotColor = isBoarding
        ? const Color(0xFF15803D)
        : isAlighting
            ? const Color(0xFF7E22CE)
            : isSelected
                ? colors.accentTeal
                : accentColor;
    final double dotSize = (isSelected || isBoarding || isAlighting) ? 14 : 10;

    final supportsEta = _stopSupportsEta(detail.route, entry);
    final etaResult = _stopEtas[stop.stopUid];
    final isLoadingEta = _loadingEtas.contains(stop.stopUid);
    final isTapToLoad = supportsEta &&
        etaResult == null &&
        !isLoadingEta &&
        !_etaWindowStopUids.contains(stop.stopUid);
    final inlineEtaText = formatInlineStopEta(etaResult);
    final etaTrustStyle = inlineEtaText != null
        ? (etaResult!.isStale || etaResult.status == EtaStatus.stale
            ? EtaTrustStyle.stale
            : etaResult.status == EtaStatus.scheduled
                ? EtaTrustStyle.scheduled
                : EtaTrustStyle.live)
        : EtaTrustStyle.offline;
    final etaColors = HopHkTheme.etaChipColorsOf(context, etaTrustStyle);
    final etaBadgeLabel = inlineEtaText ??
        (isLoadingEta
            ? '載入中…'
            : (isTapToLoad ? '點擊載入' : '班次未提供'));

    final title = simplifyTransitDisplayName(
      stripConcessionParenthetical(
        stop.nameZh.isNotEmpty ? stop.nameZh : stop.nameEn,
      ),
    );
    final subtitle = stop.nameEn.isNotEmpty && stop.nameEn != stop.nameZh
        ? stripConcessionParenthetical(stop.nameEn)
        : '';

    return Material(
      key: Key('route_detail_stop_row_${entry.seq}'),
      color: bgColor,
      child: InkWell(
        onTap: () {
          setState(() => _selectedStopSeq = entry.seq);
          if (!_stopEtas.containsKey(stop.stopUid) &&
              !_loadingEtas.contains(stop.stopUid)) {
            _fetchSingleStopEta(detail.route, entry, _etaGeneration);
          }
        },
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Continuous vertical timeline rail + dot.
              SizedBox(
                width: 30,
                child: Column(
                  children: [
                    Expanded(
                      child: Container(
                        width: 2.5,
                        color: isFirst
                            ? Colors.transparent
                            : accentColor.withValues(alpha: 0.45),
                      ),
                    ),
                    Container(
                      key: Key('route_detail_timeline_dot_${entry.seq}'),
                      width: dotSize,
                      height: dotSize,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: colors.cardSurface,
                          width: 2,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Container(
                        width: 2.5,
                        color: isLast
                            ? Colors.transparent
                            : accentColor.withValues(alpha: 0.45),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              // Stop name + right-aligned inline ETA & section fare.
              Expanded(
                child: Container(
                  padding: const EdgeInsets.fromLTRB(0, 10, 12, 10),
                  decoration: BoxDecoration(
                    border: isLast
                        ? null
                        : Border(
                            bottom: BorderSide(
                              color: colors.cardBorder.withValues(alpha: 0.55),
                              width: 0.7,
                            ),
                          ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontWeight: isSelected
                                              ? FontWeight.w800
                                              : FontWeight.w700,
                                          fontSize: 14,
                                          color: colors.textPrimary,
                                        ),
                                      ),
                                    ),
                                    if (isBoarding) ...[
                                      const SizedBox(width: 6),
                                      const _StopRoleBadge(
                                        key: Key('route_detail_boarding_badge'),
                                        label: '上車',
                                        color: Color(0xFF15803D),
                                      ),
                                    ],
                                    if (isAlighting) ...[
                                      const SizedBox(width: 6),
                                      const _StopRoleBadge(
                                        key: Key('route_detail_alighting_badge'),
                                        label: '落車',
                                        color: Color(0xFF7E22CE),
                                      ),
                                    ],
                                  ],
                                ),
                                if (subtitle.isNotEmpty) ...[
                                  const SizedBox(height: 1),
                                  Text(
                                    subtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: colors.textSecondary,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                key: Key('route_detail_inline_eta_${entry.seq}'),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: etaColors.background,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      inlineEtaText != null
                                          ? Icons.sensors
                                          : Icons.schedule_rounded,
                                      size: 11.5,
                                      color: etaColors.foreground,
                                    ),
                                    const SizedBox(width: 3),
                                    Text(
                                      etaBadgeLabel,
                                      style: TextStyle(
                                        color: etaColors.foreground,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (stopFareCents != null) ...[
                                const SizedBox(height: 3),
                                Text(
                                  '\$${(stopFareCents / 100).toStringAsFixed(1)}',
                                  key: Key('route_detail_stop_fare_${entry.seq}'),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: colors.textSecondary,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                      if (isSelected) ...[
                        const SizedBox(height: 8),
                        Wrap(
                          key: Key('route_detail_quick_actions_${entry.seq}'),
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            _StopQuickActionChip(
                              key: Key('route_detail_set_origin_${entry.seq}'),
                              icon: Icons.trip_origin_rounded,
                              label: '設為起點',
                              onPressed: () {
                                widget.onSetPlannerOrigin?.call(stop);
                              },
                            ),
                            _StopQuickActionChip(
                              key: Key('route_detail_set_dest_${entry.seq}'),
                              icon: Icons.place_outlined,
                              label: '設為目的地',
                              onPressed: () {
                                widget.onSetPlannerDestination?.call(stop);
                              },
                            ),
                            _StopQuickActionChip(
                              key: Key('route_detail_fav_stop_${entry.seq}'),
                              icon: isFavStop
                                  ? Icons.star_rounded
                                  : Icons.star_outline_rounded,
                              label: '收藏車站',
                              active: isFavStop,
                              onPressed: () {
                                prefs?.toggleFavouriteStop(
                                  FavouriteStop(
                                    stopUid: stop.stopUid,
                                    nameEn: stop.nameEn,
                                    nameZh: stop.nameZh,
                                    operatorCode: stop.operatorCode,
                                    mode: stop.mode,
                                    stopCode: stop.stopCode,
                                    lat: stop.lat,
                                    lon: stop.lon,
                                  ),
                                );
                              },
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StopQuickActionChip extends StatelessWidget {
  const _StopQuickActionChip({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onPressed;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final fg = active ? colors.selectedFg : colors.accentTeal;
    final bg = active ? colors.selectedBg : Colors.transparent;
    final border = active ? colors.selectedBg : colors.cardBorder;
    return Material(
      color: bg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: border),
      ),
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: fg),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SectionFareDividerBar extends StatelessWidget {
  const _SectionFareDividerBar({super.key, required this.fareCents});

  final int fareCents;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: colors.etaSchedBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: colors.etaSchedFg.withValues(alpha: 0.45),
          width: 1,
        ),
      ),
      child: Row(
        children: [
          Icon(
            Icons.payments_outlined,
            size: 15,
            color: colors.etaSchedFg,
          ),
          const SizedBox(width: 6),
          Text(
            '分段收費起點 · \$${(fareCents / 100).toStringAsFixed(1)}',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: colors.etaSchedFg,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _StopRoleBadge extends StatelessWidget {
  const _StopRoleBadge({
    super.key,
    required this.label,
    required this.color,
  });

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: const TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: Colors.white,
        ),
      ),
    );
  }
}
