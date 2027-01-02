import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../config/app_config.dart';
import '../data/app_preferences.dart';
import '../data/database_manager.dart';
import '../data/models.dart';
import '../data/route_search_utils.dart';
import '../data/transit_repository.dart';
import '../data/update_manager.dart';
import '../disruptions/disruption_coordinator.dart';
import '../eta/eta_coordinator.dart';
import '../eta/eta_models.dart';
import '../map/offline_map_manager.dart';
import '../places/place_models.dart';
import '../places/smart_search_utils.dart';
import '../reminders/journey_reminder_service.dart';
import 'route_detail_screen.dart';
import 'settings_screen.dart';
import 'theme.dart';
import 'timeline_formatters.dart';
import 'widgets/eta_status_chip.dart';
import 'widgets/operator_badge.dart';
import 'widgets/ui_state_views.dart';

/// Main HopHK Transit screen: FTS5 + alias route search, operator filter chips,
/// DB version status + atomic update trigger, smart search recent history,
/// distance hints (when GPS enabled), and one-tap Set Origin / Destination.
class RouteSearchScreen extends StatefulWidget {
  const RouteSearchScreen({
    super.key,
    required this.databaseManager,
    required this.repository,
    required this.updateManager,
    required this.etaCoordinator,
    this.initialQuery = '',
    this.initialOperatorFilter = 'ALL',
    this.dbRevision = 0,
    this.permissionSource = const PlatformReminderNotifier(),
    this.offlineMapManager,
    this.disruptionCoordinator,
    this.userLat,
    this.userLon,
    this.suggestedStops = const [],
    this.onSetPlannerOrigin,
    this.onSetPlannerDestination,
    this.onSetPlannerOriginPlace,
    this.onSetPlannerDestinationPlace,
  });

  final DatabaseManager databaseManager;
  final TransitRepository repository;
  final UpdateManager updateManager;
  final EtaCoordinator etaCoordinator;
  final String initialQuery;
  final String initialOperatorFilter;
  final int dbRevision;
  final NotificationPermissionSource permissionSource;
  final OfflineMapManager? offlineMapManager;
  final DisruptionCoordinator? disruptionCoordinator;
  final double? userLat;
  final double? userLon;
  final List<TransitStop> suggestedStops;
  final ValueChanged<TransitStop>? onSetPlannerOrigin;
  final ValueChanged<TransitStop>? onSetPlannerDestination;
  final ValueChanged<PlaceResult>? onSetPlannerOriginPlace;
  final ValueChanged<PlaceResult>? onSetPlannerDestinationPlace;

  @override
  State<RouteSearchScreen> createState() => _RouteSearchScreenState();
}

class _RouteSearchScreenState extends State<RouteSearchScreen> {
  static const List<String> _operatorFilters = [
    'ALL',
    'BUS',
    'GMB',
    'MTR',
    'LRT',
    'TRAM',
    'FERRY',
  ];

  static String _modeFilterLabel(String code) => switch (code) {
        'ALL' => '全部',
        'BUS' => '巴士',
        'GMB' => '小巴',
        'MTR' => '港鐵',
        'LRT' => '輕鐵',
        'TRAM' => '電車',
        'FERRY' => '渡輪',
        _ => code,
      };

  static String _formatStopDistance(double meters) {
    if (meters > 1000) {
      return '${(meters / 1000).toStringAsFixed(1)} 公里';
    }
    final mins = (meters / 80).ceil().clamp(1, 99);
    return '${meters.round()} 米 · 步行 $mins 分鐘';
  }

  late final TextEditingController _searchController;
  late String _selectedOperator;
  List<RouteSearchEntry> _entries = const [];
  Map<String, ({int minCents, int maxCents})> _fareByRouteUid = const {};
  Map<String, EtaResult> _etaByRouteUid = const {};
  bool _fetchingEtas = false;
  int _etaSeq = 0;
  final Map<String, String> _preferredBoundByKey = {};
  final Map<String, List<RouteSearchEntry>> _searchCache = {};
  Timer? _debounceTimer;
  int _searchSeq = 0;
  bool _gpsEnabled = true;
  bool _didInitSearch = false;
  bool _loading = true;
  bool _updating = false;
  String? _statusBanner;
  bool _statusIsError = false;

  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController(text: widget.initialQuery);
    _selectedOperator = widget.initialOperatorFilter;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextGps = AppPreferencesScope.maybeOf(context)?.gpsEnabled ?? true;
    if (!_didInitSearch) {
      _didInitSearch = true;
      _gpsEnabled = nextGps;
      _runSearch();
    } else if (nextGps != _gpsEnabled) {
      _gpsEnabled = nextGps;
      _runSearch();
    }
  }

  @override
  void didUpdateWidget(covariant RouteSearchScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.dbRevision != oldWidget.dbRevision) {
      _searchCache.clear();
      _runSearch();
    } else if (widget.userLat != oldWidget.userLat ||
        widget.userLon != oldWidget.userLon) {
      _runSearch();
    }
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _scheduleDebouncedSearch() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(milliseconds: 180), () {
      if (mounted) _runSearch();
    });
  }

  String _cacheKey(String query, String operatorFilter, bool gpsEnabled) {
    final normQ = query.trim().toUpperCase();
    final bucket = gpsCacheBucket(
      gpsEnabled: gpsEnabled,
      userLat: widget.userLat,
      userLon: widget.userLon,
    );
    return '$normQ|$operatorFilter|$bucket';
  }

  TransitRoute _activeRouteFor(RouteSearchEntry entry) {
    final pref = _preferredBoundByKey[entry.key];
    if (entry.opposite != null && pref == entry.opposite!.bound) {
      return entry.opposite!;
    }
    return entry.primary;
  }

  Future<void> _fetchVisibleEtas(List<RouteSearchEntry> entries) async {
    final etaSeq = ++_etaSeq;
    final liveRoutes = <TransitRoute>[];
    for (final e in entries) {
      if (liveRoutes.length >= 20) break;
      final r = _activeRouteFor(e);
      if (r.supportsLiveEta) liveRoutes.add(r);
    }
    if (liveRoutes.isEmpty) {
      if (mounted) setState(() => _fetchingEtas = false);
      return;
    }
    if (mounted) setState(() => _fetchingEtas = true);
    try {
      final nearestStops = await widget.repository.findNearestStopForRoutes(
        liveRoutes.map((r) => r.routeUid).toList(growable: false),
        refLat: _gpsEnabled ? widget.userLat : null,
        refLon: _gpsEnabled ? widget.userLon : null,
      );
      if (!mounted || etaSeq != _etaSeq) return;
      final queries = <EtaQuery>[];
      final queryRouteUids = <String>[];
      for (final r in liveRoutes) {
        final stop = nearestStops[r.routeUid];
        if (stop == null) continue;
        queries.add(
          EtaQuery(
            operatorCode: r.operatorCode,
            routeCode: r.routeCode,
            bound: r.bound,
            svcType: r.svcType,
            stopUid: stop.stopUid,
            stopCode: stop.stopCode,
            hasEta: true,
            origEn: r.origEn,
            destEn: r.destEn,
            origZh: r.origZh,
            destZh: r.destZh,
          ),
        );
        queryRouteUids.add(r.routeUid);
      }
      if (queries.isEmpty) {
        if (mounted && etaSeq == _etaSeq) setState(() => _fetchingEtas = false);
        return;
      }
      final batch = await widget.etaCoordinator.fetchBatch(queries);
      if (!mounted || etaSeq != _etaSeq) return;
      final updated = Map<String, EtaResult>.from(_etaByRouteUid);
      for (var i = 0; i < batch.length && i < queryRouteUids.length; i++) {
        updated[queryRouteUids[i]] = batch[i];
      }
      setState(() {
        _etaByRouteUid = updated;
        _fetchingEtas = false;
      });
    } catch (_) {
      if (mounted && etaSeq == _etaSeq) setState(() => _fetchingEtas = false);
    }
  }

  Future<void> _runSearch() async {
    _debounceTimer?.cancel();
    final seq = ++_searchSeq;
    final query = _searchController.text;
    final op = _selectedOperator;
    final gpsEnabled = _gpsEnabled;
    final key = _cacheKey(query, op, gpsEnabled);
    final cached = _searchCache[key];
    if (cached != null) {
      setState(() {
        _entries = cached;
        _loading = false;
      });
      unawaited(_fetchVisibleEtas(cached));
      return;
    }

    setState(() => _loading = true);
    try {
      final results = await widget.repository.searchRoutes(
        query: query,
        operatorFilter: op,
      );
      if (!mounted || seq != _searchSeq) return;
      Map<String, double> distances = const {};
      if (gpsEnabled &&
          widget.userLat != null &&
          widget.userLon != null &&
          results.isNotEmpty) {
        try {
          distances = await widget.repository.findNearestStopDistancesForRoutes(
            results.map((r) => r.routeUid).toList(growable: false),
            widget.userLat!,
            widget.userLon!,
          );
        } catch (_) {
          distances = const {};
        }
      }
      Map<String, ({int minCents, int maxCents})> fares = const {};
      if (results.isNotEmpty) {
        try {
          fares = await widget.repository.getFareRangesForRoutes(results);
        } catch (_) {
          fares = const {};
        }
      }
      if (!mounted || seq != _searchSeq) return;
      final built = buildRouteSearchEntries(
        routes: results,
        query: query,
        gpsEnabled: gpsEnabled,
        distancesByRouteUid: distances,
      );
      _searchCache[key] = built;
      setState(() {
        _entries = built;
        _fareByRouteUid = {..._fareByRouteUid, ...fares};
        _loading = false;
      });
      unawaited(_fetchVisibleEtas(built));
    } catch (e) {
      if (!mounted || seq != _searchSeq) return;
      setState(() {
        _loading = false;
        _statusBanner = '搜尋失敗，請稍後重試';
        _statusIsError = true;
      });
    }
  }

  Future<void> _checkForUpdates() async {
    setState(() {
      _updating = true;
      _statusBanner = '正在檢查資料更新…';
      _statusIsError = false;
    });
    final res = await widget.updateManager.checkAndApplyUpdate();
    if (!mounted) return;
    setState(() {
      _updating = false;
      _statusBanner = res.message;
      _statusIsError = !res.isSuccess;
    });
    if (res.status == UpdateStatus.updated) {
      _searchCache.clear();
      await _runSearch();
    }
  }

  Future<void> _rollbackLkg() async {
    try {
      final info = await widget.databaseManager.rollbackToLastKnownGood();
      if (!mounted) return;
      setState(() {
        _statusBanner = '已還原至版本 ${info.dataVersion}';
        _statusIsError = false;
      });
      _searchCache.clear();
      await _runSearch();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusBanner = '還原版本失敗，請稍後重試';
        _statusIsError = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ver = widget.databaseManager.currentVersionInfo;
    final colors = HopHkColors.of(context);
    return Scaffold(
      backgroundColor: colors.surfaceBg,
      appBar: AppBar(
        backgroundColor: colors.cardSurface,
        foregroundColor: colors.textPrimary,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '搜尋路線',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: colors.textPrimary,
              ),
            ),
            Text(
              '香港公共交通離線資料庫',
              style: TextStyle(fontSize: 11, color: colors.textMuted),
            ),
          ],
        ),
        actions: [
          IconButton(
            key: const Key('open_settings_button'),
            tooltip: 'Settings & reminder permissions',
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => SettingsScreen(
                    permissionSource: widget.permissionSource,
                    databaseManager: widget.databaseManager,
                    updateManager: widget.updateManager,
                    onDataUpdated: _runSearch,
                  ),
                ),
              );
            },
            icon: const Icon(Icons.settings_outlined),
          ),
        ],
      ),
      body: Column(
        children: [
          if (AppPreferencesScope.maybeOf(context) case final prefs?
              when prefs.favouriteRoutes.isNotEmpty)
            Container(
              key: const Key('search_fav_routes_bar'),
              width: double.infinity,
              color: colors.cardSurface,
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  const Icon(Icons.star, size: 16, color: Color(0xFFB45309)),
                  for (final r in prefs.favouriteRoutes)
                    ActionChip(
                      key: Key('search_fav_route_${r.routeUid}'),
                      label: Text(
                        '${r.operatorCode} ${stripGmbRegionPrefix(r.operatorCode, r.routeCode)}',
                      ),
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => RouteDetailScreen(
                              initialRouteUid: r.routeUid,
                              repository: widget.repository,
                              etaCoordinator: widget.etaCoordinator,
                              offlineMapManager: widget.offlineMapManager,
                              disruptionCoordinator:
                                  widget.disruptionCoordinator,
                              onSetPlannerOrigin: widget.onSetPlannerOrigin,
                              onSetPlannerDestination:
                                  widget.onSetPlannerDestination,
                            ),
                          ),
                        );
                      },
                    ),
                ],
              ),
            ),
          Container(
            key: const Key('search_header_container'),
            color: colors.cardSurface,
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  key: const Key('route_search_input'),
                  controller: _searchController,
                  textInputAction: TextInputAction.search,
                  onChanged: (_) => _scheduleDebouncedSearch(),
                  onSubmitted: (q) {
                    AppPreferencesScope.maybeOf(context)?.addRecentSearch(q);
                    _runSearch();
                  },
                  decoration: InputDecoration(
                    hintText: '搜尋路線或車站（例如：101、中環、荃灣）',
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: _searchController.text.isNotEmpty
                        ? IconButton(
                            tooltip: '清除搜尋',
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              _searchController.clear();
                              _runSearch();
                            },
                          )
                        : null,
                  ),
                ),
                if (AppPreferencesScope.maybeOf(context) case final prefs?
                    when _searchController.text.trim().isEmpty &&
                        prefs.recentSearches.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    key: const Key('search_recent_bar'),
                    spacing: 6,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      const Icon(Icons.history, size: 15, color: Color(0xFF64748B)),
                      for (final q in prefs.recentSearches)
                        ActionChip(
                          key: Key('search_recent_chip_$q'),
                          label: Text(q, style: const TextStyle(fontSize: 12)),
                          onPressed: () {
                            _searchController.text = q;
                            _runSearch();
                          },
                        ),
                      TextButton(
                        key: const Key('search_recent_clear_button'),
                        onPressed: prefs.clearRecentSearches,
                        child: const Text('清除', style: TextStyle(fontSize: 12)),
                      ),
                    ],
                  ),
                ],
                if (widget.suggestedStops.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Builder(
                    builder: (context) {
                      final prefs = AppPreferencesScope.maybeOf(context);
                      final showDistance = (prefs?.gpsEnabled ?? true) &&
                          widget.userLat != null &&
                          widget.userLon != null;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final s in widget.suggestedStops)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: Card(
                                key: Key('search_stop_card_${s.stopUid}'),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 8,
                                  ),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          const Icon(Icons.place_outlined, size: 16),
                                          const SizedBox(width: 6),
                                          Expanded(
                                            child: Text(
                                              simplifyTransitDisplayName(
                                                stripConcessionParenthetical(
                                                  s.nameZh.isNotEmpty
                                                      ? s.nameZh
                                                      : s.nameEn,
                                                ),
                                              ),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 13,
                                                fontWeight: FontWeight.w600,
                                                color: colors.textPrimary,
                                              ),
                                            ),
                                          ),
                                          if (showDistance)
                                            Text(
                                              formatDistanceHint(
                                                haversineDistanceMeters(
                                                  widget.userLat!,
                                                  widget.userLon!,
                                                  s.lat,
                                                  s.lon,
                                                ),
                                              ),
                                              key: Key('search_stop_dist_${s.stopUid}'),
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: colors.textSecondary,
                                              ),
                                            ),
                                        ],
                                      ),
                                      if (widget.onSetPlannerOrigin != null ||
                                          widget.onSetPlannerDestination != null) ...[
                                        const SizedBox(height: 4),
                                        Wrap(
                                          spacing: 6,
                                          children: [
                                            if (widget.onSetPlannerOrigin != null)
                                              ActionChip(
                                                key: Key('search_set_origin_${s.stopUid}'),
                                                label: const Text(
                                                  '設為起點',
                                                  style: TextStyle(fontSize: 11),
                                                ),
                                                onPressed: () =>
                                                    widget.onSetPlannerOrigin!(s),
                                              ),
                                            if (widget.onSetPlannerDestination != null)
                                              ActionChip(
                                                key: Key('search_set_dest_${s.stopUid}'),
                                                label: const Text(
                                                  '設為目的地',
                                                  style: TextStyle(fontSize: 11),
                                                ),
                                                onPressed: () =>
                                                    widget.onSetPlannerDestination!(s),
                                              ),
                                          ],
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                ],
                const SizedBox(height: 10),
                SizedBox(
                  height: HopHkTheme.isLargeText(context) ? 52 : 36,
                  child: ListView.separated(
                    key: const Key('operator_filter_list'),
                    scrollDirection: Axis.horizontal,
                    itemCount: _operatorFilters.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 6),
                    itemBuilder: (context, index) {
                      final op = _operatorFilters[index];
                      final selected = _selectedOperator == op;
                      return ChoiceChip(
                        key: Key('op_filter_$op'),
                        selected: selected,
                        label: Text(
                          _modeFilterLabel(op),
                          style: const TextStyle(fontSize: 12),
                        ),
                        visualDensity: HopHkTheme.isLargeText(context)
                            ? VisualDensity.standard
                            : VisualDensity.compact,
                        onSelected: (_) {
                          setState(() => _selectedOperator = op);
                          _runSearch();
                        },
                      );
                    },
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    Text(
                      '${_entries.length} 條路線',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: colors.textSecondary,
                      ),
                    ),
                  ],
                ),
                if (_statusBanner != null) ...[
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: _statusIsError
                          ? colors.dangerBg
                          : colors.etaLiveBg,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      _statusBanner!,
                      style: TextStyle(
                        fontSize: 12,
                        color: _statusIsError
                            ? colors.dangerFg
                            : colors.etaLiveFg,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _entries.isEmpty
                ? SingleChildScrollView(
                    key: const Key('empty_search_state'),
                    padding: const EdgeInsets.all(16),
                    child: HopHkEmptyView(
                      icon: Icons.search_off_outlined,
                      title: '找不到相符的路線或車站',
                      subtitle: '可嘗試簡化關鍵字或更新路線資料',
                      action: FilledButton.icon(
                        key: const Key('empty_search_update_button'),
                        onPressed: _updating ? null : _checkForUpdates,
                        icon: _updating
                            ? SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color:
                                      Theme.of(context).colorScheme.onPrimary,
                                ),
                              )
                            : const Icon(Icons.system_update_alt),
                        label: Text(
                          _updating ? '更新中…' : '更新路線資料',
                        ),
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.all(14),
                    itemCount: _entries.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (context, index) =>
                        _buildRouteCard(_entries[index]),
                  ),
          ),
        ],
      ),
    );
  }

  void _toggleEntryDirection(RouteSearchEntry entry) {
    final opp = entry.opposite;
    if (opp == null) return;
    final current = entry.routeForPreferredBound(_preferredBoundByKey[entry.key]);
    final next = identical(current, entry.primary) ? opp : entry.primary;
    setState(() {
      _preferredBoundByKey[entry.key] = next.bound.trim().toUpperCase();
    });
  }

  Widget _buildRouteCard(RouteSearchEntry entry) {
    final route = entry.routeForPreferredBound(_preferredBoundByKey[entry.key]);
    final origEnDisp =
        simplifyTransitDisplayName(stripConcessionParenthetical(route.origEn));
    final destEnDisp =
        simplifyTransitDisplayName(stripConcessionParenthetical(route.destEn));
    final origZhDisp =
        simplifyTransitDisplayName(stripConcessionParenthetical(route.origZh));
    final destZhDisp =
        simplifyTransitDisplayName(stripConcessionParenthetical(route.destZh));
    final distText = (_gpsEnabled && entry.nearestDistanceMeters != null)
        ? formatDistanceHint(entry.nearestDistanceMeters!)
        : '';

    return Card(
      key: Key('route_entry_${entry.key}'),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => RouteDetailScreen(
                initialRouteUid: route.routeUid,
                repository: widget.repository,
                etaCoordinator: widget.etaCoordinator,
                offlineMapManager: widget.offlineMapManager,
                disruptionCoordinator: widget.disruptionCoordinator,
                onSetPlannerOrigin: widget.onSetPlannerOrigin,
                onSetPlannerDestination: widget.onSetPlannerDestination,
              ),
            ),
          );
        },
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Builder(
            builder: (context) {
              final large = HopHkTheme.isLargeText(context);
              final c = HopHkColors.of(context);
              final tagChips = entry.tags.isNotEmpty
                  ? Wrap(
                      spacing: 4,
                      runSpacing: 4,
                      children: [
                        for (final tag in entry.tags)
                          Container(
                            key: Key('route_tag_${route.routeCode}_$tag'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: c.etaStaleBg,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              tag,
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                                color: c.textSecondary,
                              ),
                            ),
                          ),
                      ],
                    )
                  : null;
              final dirToggle = entry.hasDirectionToggle
                  ? TextButton.icon(
                      key: Key('route_dir_toggle_${entry.key}'),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        minimumSize: const Size(0, 28),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () => _toggleEntryDirection(entry),
                      icon: const Icon(Icons.swap_horiz, size: 14),
                      label: const Text(
                        '切換方向',
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
                      ),
                    )
                  : null;
              final distWidget = distText.isNotEmpty
                  ? Text(
                      distText,
                      key: Key('route_dist_${entry.key}'),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: c.accentTeal,
                      ),
                    )
                  : null;
              final routePrimary = (origZhDisp.isNotEmpty || destZhDisp.isNotEmpty)
                  ? '$origZhDisp → $destZhDisp'
                  : '$origEnDisp → $destEnDisp';
              final routeSecondary = (origZhDisp.isNotEmpty || destZhDisp.isNotEmpty)
                  ? '$origEnDisp → $destEnDisp'
                  : '';
              final routeDetails = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    routePrimary,
                    maxLines: large ? null : 2,
                    overflow: large ? null : TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                    ),
                  ),
                  if (routeSecondary.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      routeSecondary,
                      maxLines: large ? null : 1,
                      overflow: large ? null : TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textSecondary,
                      ),
                    ),
                  ],
                  if (tagChips != null) ...[
                    const SizedBox(height: 4),
                    tagChips,
                  ],
                  if (route.matchedStopName != null &&
                      route.matchedStopName!.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      '途經車站：${route.matchedStopName}',
                      maxLines: large ? null : 1,
                      overflow: large ? null : TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: c.accentTeal,
                      ),
                    ),
                  ],
                ],
              );
              final badge = ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 112),
                child: OperatorRouteBadge(
                  operatorCode: route.operatorCode,
                  routeCode: route.routeCode,
                  compact: true,
                ),
              );
              final fareRange = _fareByRouteUid[route.routeUid] ??
                  (entry.opposite != null
                      ? _fareByRouteUid[entry.opposite!.routeUid]
                      : null);
              final String fareText;
              if (fareRange != null) {
                final maxStr = '\$${(fareRange.maxCents / 100).toStringAsFixed(1)}';
                final minStr = '\$${(fareRange.minCents / 100).toStringAsFixed(1)}';
                final isRail = route.operatorCode.toUpperCase() == 'MTR' ||
                    route.operatorCode.toUpperCase() == 'AEL' ||
                    route.operatorCode.toUpperCase() == 'LRT';
                fareText = (isRail && fareRange.minCents != fareRange.maxCents)
                    ? '$minStr–$maxStr'
                    : maxStr;
              } else {
                fareText = '車費未提供';
              }
              final etaRes = _etaByRouteUid[route.routeUid];
              final Widget etaChip;
              if (!route.supportsLiveEta) {
                etaChip = const EtaStatusChip(
                  status: EtaStatus.staticOnly,
                  labelOverride: '班次',
                );
              } else if (etaRes != null && etaRes.entries.isNotEmpty) {
                final firstEntry = etaRes.entries.first;
                final firstMins = firstEntry.minutes ??
                    (firstEntry.etaTime != null
                        ? (firstEntry.etaTime!
                                    .toUtc()
                                    .difference(DateTime.now().toUtc())
                                    .inSeconds /
                                60.0)
                            .round()
                        : null);
                final etaLabel = firstMins == null
                    ? '即時'
                    : (firstMins <= 1 ? '即將到站' : '$firstMins 分');
                etaChip = EtaStatusChip(
                  status: etaRes.status,
                  labelOverride: etaLabel,
                );
              } else if (etaRes != null) {
                etaChip = const EtaStatusChip(
                  status: EtaStatus.noService,
                  labelOverride: '暫無預報',
                );
              } else if (_fetchingEtas) {
                etaChip = const EtaStatusChip(
                  status: EtaStatus.stale,
                  labelOverride: '查詢中',
                );
              } else {
                etaChip = const EtaStatusChip(
                  status: EtaStatus.staticOnly,
                  labelOverride: '即時預報',
                );
              }
              final boundText = Text(
                fareText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: c.textSecondary,
                ),
              );
              if (large) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        badge,
                        etaChip,
                        boundText,
                        if (distWidget != null) distWidget,
                      ],
                    ),
                    const SizedBox(height: 8),
                    routeDetails,
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  badge,
                  const SizedBox(width: 10),
                  Expanded(child: routeDetails),
                  const SizedBox(width: 8),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 88),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        etaChip,
                        const SizedBox(height: 4),
                        boundText,
                        if (distWidget != null) ...[
                          const SizedBox(height: 2),
                          distWidget,
                        ],
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
