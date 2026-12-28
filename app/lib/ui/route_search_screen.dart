import 'package:material_ui/material_ui.dart';

import '../config/app_config.dart';
import '../data/app_preferences.dart';
import '../data/database_manager.dart';
import '../data/models.dart';
import '../data/transit_repository.dart';
import '../data/update_manager.dart';
import '../eta/eta_coordinator.dart';
import '../eta/eta_models.dart';
import '../places/place_models.dart';
import '../places/smart_search_utils.dart';
import '../reminders/journey_reminder_service.dart';
import 'route_detail_screen.dart';
import 'settings_screen.dart';
import 'theme.dart';
import 'widgets/eta_status_chip.dart';
import 'widgets/operator_badge.dart';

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
    'KMB',
    'LWB',
    'CTB',
    'NLB',
    'GMB',
    'MTR',
    'AEL',
    'LRT',
    'MTR_BUS',
    'TRAM',
    'FERRY',
  ];

  late final TextEditingController _searchController;
  late String _selectedOperator;
  List<TransitRoute> _routes = const [];
  bool _loading = true;
  bool _updating = false;
  String? _statusBanner;
  bool _statusIsError = false;

  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController(text: widget.initialQuery);
    _selectedOperator = widget.initialOperatorFilter;
    _runSearch();
  }

  @override
  void didUpdateWidget(covariant RouteSearchScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.dbRevision != oldWidget.dbRevision) {
      _runSearch();
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _runSearch() async {
    setState(() => _loading = true);
    try {
      final results = await widget.repository.searchRoutes(
        query: _searchController.text,
        operatorFilter: _selectedOperator,
      );
      if (!mounted) return;
      setState(() {
        _routes = results;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _statusBanner = 'Search failed: $e';
        _statusIsError = true;
      });
    }
  }

  Future<void> _checkForUpdates() async {
    setState(() {
      _updating = true;
      _statusBanner = 'Checking signed manifest...';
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
      await _runSearch();
    }
  }

  Future<void> _rollbackLkg() async {
    try {
      final info = await widget.databaseManager.rollbackToLastKnownGood();
      if (!mounted) return;
      setState(() {
        _statusBanner = 'Rolled back to ${info.dataVersion}';
        _statusIsError = false;
      });
      await _runSearch();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusBanner = 'Rollback failed: $e';
        _statusIsError = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ver = widget.databaseManager.currentVersionInfo;
    return Scaffold(
      appBar: AppBar(
        title: const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'HopHK Transit',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
            ),
            Text(
              'Hong Kong Tier-A Offline DB + Direct ETA',
              style: TextStyle(fontSize: 11, color: Colors.white70),
            ),
          ],
        ),
        actions: [
          if (AppPreferencesScope.maybeOf(context) case final prefs?)
            IconButton(
              key: const Key('toggle_large_text_button'),
              tooltip: prefs.largeTextMode
                  ? 'Disable Large Text Mode'
                  : 'Enable Large Text Mode (JoyYou default)',
              onPressed: prefs.toggleLargeTextMode,
              icon: Icon(
                prefs.largeTextMode
                    ? Icons.format_size
                    : Icons.text_fields,
                color: prefs.largeTextMode
                    ? const Color(0xFFFDE68A)
                    : Colors.white,
              ),
            ),
          if (ver.hasLastKnownGood)
            IconButton(
              tooltip: 'Rollback to last-known-good DB',
              onPressed: _updating ? null : _rollbackLkg,
              icon: const Icon(Icons.history),
            ),
          IconButton(
            key: const Key('check_update_button'),
            tooltip: 'Check for signed DB update',
            onPressed: _updating ? null : _checkForUpdates,
            icon: _updating
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.system_update_alt),
          ),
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
              color: const Color(0xFFF8FAFC),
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
                      label: Text('${r.operatorCode} ${r.routeCode}'),
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => RouteDetailScreen(
                              initialRouteUid: r.routeUid,
                              repository: widget.repository,
                              etaCoordinator: widget.etaCoordinator,
                            ),
                          ),
                        );
                      },
                    ),
                ],
              ),
            ),
          Container(
            color: Colors.white,
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  key: const Key('route_search_input'),
                  controller: _searchController,
                  textInputAction: TextInputAction.search,
                  onChanged: (_) => _runSearch(),
                  onSubmitted: (q) {
                    AppPreferencesScope.maybeOf(context)?.addRecentSearch(q);
                    _runSearch();
                  },
                  decoration: InputDecoration(
                    hintText: 'Search route or stop (e.g. 1A, Central, 尖沙咀, TWL)',
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: _searchController.text.isNotEmpty
                        ? IconButton(
                            tooltip: 'Clear search',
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
                                                s.nameZh.isNotEmpty
                                                    ? s.nameZh
                                                    : s.nameEn,
                                              ),
                                              style: const TextStyle(
                                                fontSize: 13,
                                                fontWeight: FontWeight.w600,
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
                                              style: const TextStyle(
                                                fontSize: 11,
                                                color: Color(0xFF475569),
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
                        label: Text(op, style: const TextStyle(fontSize: 12)),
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
                  children: [
                    Icon(
                      ver.isSeed ? Icons.storage_outlined : Icons.verified_user,
                      size: 14,
                      color: Colors.grey.shade600,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'DB: ${ver.dataVersion}${ver.isSeed ? ' (bundled seed)' : ' (verified)'}',
                        maxLines: HopHkTheme.isLargeText(context) ? null : 1,
                        overflow: HopHkTheme.isLargeText(context)
                            ? null
                            : TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: Colors.grey.shade700,
                        ),
                      ),
                    ),
                    Text(
                      '${_routes.length} routes',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: Colors.grey.shade700,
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
                          ? const Color(0xFFFEE2E2)
                          : const Color(0xFFE0F2FE),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      _statusBanner!,
                      style: TextStyle(
                        fontSize: 12,
                        color: _statusIsError
                            ? const Color(0xFF991B1B)
                            : const Color(0xFF075985),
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
                : _routes.isEmpty
                ? Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        key: const Key('empty_search_state'),
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.search_off_outlined,
                            size: 36,
                            color: Colors.grey.shade500,
                          ),
                          const SizedBox(height: 10),
                          const Text(
                            'No matching routes or stops found.',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF334155),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            'Active data: ${ver.dataVersion}${ver.isSeed || ver.dataVersion == AppConfig.seedDataVersion ? ' (sample/fixture DB)' : ''}',
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              fontSize: 12,
                              color: Color(0xFF64748B),
                            ),
                          ),
                          const SizedBox(height: 14),
                          FilledButton.icon(
                            key: const Key('empty_search_update_button'),
                            onPressed: _updating ? null : _checkForUpdates,
                            icon: _updating
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                : const Icon(Icons.system_update_alt),
                            label: Text(
                              _updating ? 'Updating...' : 'Update transit data',
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.all(14),
                    itemCount: _routes.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (context, index) =>
                        _buildRouteCard(_routes[index]),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildRouteCard(TransitRoute route) {
    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => RouteDetailScreen(
                initialRouteUid: route.routeUid,
                repository: widget.repository,
                etaCoordinator: widget.etaCoordinator,
              ),
            ),
          );
        },
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Builder(
            builder: (context) {
              final large = HopHkTheme.isLargeText(context);
              final routeDetails = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${route.origEn} → ${route.destEn}',
                    maxLines: large ? null : 1,
                    overflow: large ? null : TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (route.origZh.isNotEmpty || route.destZh.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      '${route.origZh} → ${route.destZh}',
                      maxLines: large ? null : 1,
                      overflow: large ? null : TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.grey.shade700,
                      ),
                    ),
                  ],
                  if (route.matchedStopName != null &&
                      route.matchedStopName!.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      'Stop match: ${route.matchedStopName}',
                      maxLines: large ? null : 1,
                      overflow: large ? null : TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF00796B),
                      ),
                    ),
                  ],
                ],
              );
              final badge = OperatorRouteBadge(
                operatorCode: route.operatorCode,
                routeCode: route.routeCode,
                compact: true,
              );
              final etaChip = EtaStatusChip(
                status: route.supportsLiveEta
                    ? EtaStatus.live
                    : EtaStatus.staticOnly,
                labelOverride: route.supportsLiveEta ? 'ETA' : 'Static',
              );
              final boundText = Text(
                route.boundLabel,
                style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
              );
              if (large) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [badge, etaChip, boundText],
                    ),
                    const SizedBox(height: 8),
                    routeDetails,
                  ],
                );
              }
              return Row(
                children: [
                  badge,
                  const SizedBox(width: 12),
                  Expanded(child: routeDetails),
                  const SizedBox(width: 8),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      etaChip,
                      const SizedBox(height: 4),
                      boundText,
                    ],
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
