import 'dart:async';
import 'dart:isolate';

import 'package:material_ui/material_ui.dart';

import '../data/app_preferences.dart';
import '../data/database_manager.dart';
import '../data/models.dart';
import '../data/transit_repository.dart';
import '../disruptions/disruption_coordinator.dart';
import '../disruptions/disruption_models.dart';
import '../disruptions/typhoon_warning_service.dart';
import '../eta/eta_coordinator.dart';
import '../eta/eta_models.dart';
import '../eta/eta_trust.dart';
import '../eta/tram_ferry_mappings.dart';
import '../map/route_shape.dart';
import '../places/place_models.dart';
import '../places/place_search_service.dart';
import '../reminders/journey_reminder_service.dart';
import '../routing/mtr_exit_recommender.dart';
import '../routing/routing.dart';
import '../routing/sqlite_routing_loader.dart';
import '../routing/walk_penalty.dart';
import 'theme.dart';
import 'widgets/itinerary_card.dart';
import 'widgets/operator_badge.dart';
import 'widgets/unified_place_stop_picker.dart';

/// Four ranking chips locked by Doll for UI Stage 2 Journey Planner.
enum PlannerRankMode { fastest, cheapest, fewestTransfers, leastWalking }

/// Top-level isolate entry point so planning never blocks the UI thread on live DBs.
RoutingResult _runPlanInIsolate(
  (RoutingGraph, RoutingQuery, Map<String, WalkPenaltyProfile>) args,
) {
  final (graph, query, walkPenalties) = args;
  return JourneyRouter(graph, walkPenalties: walkPenalties).plan(query);
}

/// Top-level isolate dispatcher so the closure passed to [Isolate.run] captures
/// ONLY the sendable [args] record and NEVER `State`/`BuildContext`/completers.
Future<RoutingResult> planInIsolate(
  (RoutingGraph, RoutingQuery, Map<String, WalkPenaltyProfile>) args,
) =>
    Isolate.run(() => _runPlanInIsolate(args));

String _fmtDuration(int sec) {
  final mins = (sec / 60).ceil();
  if (mins < 60) return '$mins min';
  final h = mins ~/ 60;
  final m = mins % 60;
  return '${h}h ${m}m';
}

/// Offline-first Journey Planner screen (T14 / P1b exit).
///
/// Uses the pure-Dart [JourneyRouter] on DDL v2 static data (with graph caching keyed
/// by DB `dataVersion` and isolate execution for large live graphs), then optionally
/// enriches top-K transit legs with fault-isolated direct Tier-A ETAs via [EtaCoordinator].
class JourneyPlannerScreen extends StatefulWidget {
  const JourneyPlannerScreen({
    super.key,
    required this.databaseManager,
    required this.repository,
    required this.etaCoordinator,
    this.initialGraph,
    this.initialOrigin,
    this.initialDestination,
    this.initialDepartureTime,
    this.initialResult,
    this.disruptionOverlay = const DisruptionOverlay.empty(),
    this.enableEtaEnrichment = true,
    this.placeSearchService,
    this.disruptionCoordinator,
    this.typhoonWarningService,
    this.initialTyphoonWarning,
    this.externalOrigin,
    this.externalDestination,
    this.externalOriginPlace,
    this.externalDestinationPlace,
    this.externalEndpointSeq = 0,
    this.autoRefreshInterval = kEtaAutoRefreshInterval,
    this.nowFn,
    this.reminderController,
  });

  final DatabaseManager databaseManager;
  final TransitRepository repository;
  final EtaCoordinator etaCoordinator;

  /// Optional preloaded graph (used in tests / pre-warmed sessions).
  final RoutingGraph? initialGraph;
  final TransitStop? initialOrigin;
  final TransitStop? initialDestination;
  final DateTime? initialDepartureTime;
  final RoutingResult? initialResult;
  final DisruptionOverlay disruptionOverlay;
  final bool enableEtaEnrichment;

  /// Optional shared Tier-A HK gov place search service (defaults to an owned instance).
  final PlaceSearchService? placeSearchService;

  /// Optional shared live Tier-A disruption coordinator (injected from HopHkApp or tests).
  final DisruptionCoordinator? disruptionCoordinator;

  /// Optional Tier-A HKO warnsum service for T22 typhoon island-return advisories.
  final TyphoonWarningService? typhoonWarningService;

  /// Optional initial typhoon warning state (used in tests / goldens).
  final TyphoonWarningState? initialTyphoonWarning;

  /// Optional external stop/place override from the Nearby/Map tab.
  /// Increment [externalEndpointSeq] whenever a new endpoint is pushed.
  final TransitStop? externalOrigin;
  final TransitStop? externalDestination;
  final PlaceResult? externalOriginPlace;
  final PlaceResult? externalDestinationPlace;
  final int externalEndpointSeq;

  /// Foreground-only ETA auto-refresh interval (T28: 60s).
  final Duration autoRefreshInterval;

  /// Injectable clock for deterministic trust/staleness tests.
  final DateTime Function()? nowFn;

  /// Optional opt-in alighting & leave-by reminder controller (T29).
  final JourneyReminderController? reminderController;

  @override
  State<JourneyPlannerScreen> createState() => _JourneyPlannerScreenState();
}

class _JourneyPlannerScreenState extends State<JourneyPlannerScreen>
    with WidgetsBindingObserver {
  late final PlaceSearchService _placeSearchService;
  late final JourneyReminderController _reminderController;
  int _leaveByBufferMin = 3;

  TransitStop? _origin;
  TransitStop? _destination;
  PlaceResult? _originPlace;
  PlaceResult? _destinationPlace;
  late DateTime _departureTime;
  bool _isPublicHoliday = false;
  double _walkSpeedMps = AppPreferencesController.defaultWalkSpeedMps;
  bool _userOverrodeWalkSpeed = false;
  bool _badWeather = false;
  PlannerRankMode _rankMode = PlannerRankMode.fastest;
  FareProfile _fareProfile = FareProfile.adult;
  bool _userOverrodeFareProfile = false;
  bool _lastLargeTextMode = false;

  RoutingGraph? _cachedGraph;
  String? _cachedVersion;
  Map<String, List<MtrExitPoint>> _mtrExitsByStation = const {};
  Map<String, WalkPenaltyProfile> _walkPenalties = const {};
  bool _planning = false;
  String? _error;
  RoutingResult? _result;
  DisruptionSnapshot? _disruptionSnapshot;
  late TyphoonWarningState _typhoonWarning;

  final Map<String, EtaResult> _legEtas = {};
  bool _enrichingEta = false;
  bool _appInForeground = true;
  Timer? _etaRefreshTimer;
  int _planGen = 0;

  DateTime _now() => (widget.nowFn ?? DateTime.now)();

  void _onReminderChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _typhoonWarning = widget.initialTyphoonWarning ?? TyphoonWarningState.clear;
    _placeSearchService = widget.placeSearchService ?? PlaceSearchService();
    _reminderController = widget.reminderController ??
        JourneyReminderController(
          locationSource: const GeolocatorReminderLocationSource(),
          notifier: const PlatformReminderNotifier(),
          nowFn: widget.nowFn,
        );
    _reminderController.addListener(_onReminderChanged);
    _origin = widget.externalOrigin ?? widget.initialOrigin;
    _originPlace = widget.externalOrigin == null ? widget.externalOriginPlace : null;
    if (widget.typhoonWarningService != null) {
      _refreshTyphoonWarning();
    }
    _destination = widget.externalDestination ?? widget.initialDestination;
    _destinationPlace =
        widget.externalDestination == null ? widget.externalDestinationPlace : null;
    _departureTime = widget.initialDepartureTime ?? DateTime.now();
    _cachedGraph = widget.initialGraph;
    _result = widget.initialResult;
    if (widget.disruptionCoordinator != null) {
      _disruptionSnapshot = widget.disruptionCoordinator!.currentSnapshot;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _refreshDisruptions();
      });
    }
    if (_result != null && widget.enableEtaEnrichment) {
      final gen = _planGen;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && gen == _planGen) {
          _enrichTopItineraries(_result!.itineraries, gen);
        }
      });
      _startEtaRefreshTimer();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (active == _appInForeground) return;
    _appInForeground = active;
    if (active) {
      _startEtaRefreshTimer();
      if (_result != null && widget.enableEtaEnrichment && _isRouteVisible()) {
        unawaited(_enrichTopItineraries(_result!.itineraries, _planGen));
      }
    } else {
      _stopEtaRefreshTimer();
    }
  }

  bool _isRouteVisible() {
    if (!mounted) return false;
    final route = ModalRoute.of(context);
    return route == null || route.isCurrent;
  }

  void _startEtaRefreshTimer() {
    _stopEtaRefreshTimer();
    if (!_appInForeground || !widget.enableEtaEnrichment) return;
    if (widget.autoRefreshInterval <= Duration.zero) return;
    _etaRefreshTimer = Timer.periodic(widget.autoRefreshInterval, (_) {
      if (!mounted || !_appInForeground || !_isRouteVisible()) return;
      if (_result == null || _enrichingEta) return;
      unawaited(_enrichTopItineraries(_result!.itineraries, _planGen));
    });
  }

  void _stopEtaRefreshTimer() {
    _etaRefreshTimer?.cancel();
    _etaRefreshTimer = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final prefs = AppPreferencesScope.maybeOf(context);
    if (prefs != null && !_userOverrodeWalkSpeed && _walkSpeedMps != prefs.walkSpeedMps) {
      _walkSpeedMps = prefs.walkSpeedMps;
    }
    final largeOn = prefs?.largeTextMode ?? false;
    if (largeOn && !_lastLargeTextMode && !_userOverrodeFareProfile) {
      _fareProfile = FareProfile.joyYou;
    }
    _lastLargeTextMode = largeOn;
  }

  bool get _isDepartNow {
    if (widget.initialDepartureTime != null) {
      final diff = DateTime.now().difference(_departureTime).abs();
      return diff <= const Duration(minutes: 10);
    }
    return DateTime.now().difference(_departureTime).abs() <= const Duration(minutes: 10);
  }

  Future<void> _showInfoDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('planner_info_dialog'),
        title: const Text('Fare, BBI & ETA Notes'),
        content: const SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Community BBI Attribution',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 4),
              Text(
                'Community BBI data © Hong Kong Bus/Rail Wiki contributors (CC BY-SA). Primary operator BBI rules override wiki rules.',
              ),
              SizedBox(height: 12),
              Text(
                'Known BBI Gaps (Excluded)',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 4),
              Text(
                'Includes known operator BBI rules plus wiki cross-op rules (KMB↔TRAM, KMB↔AMS GMB [JoyYou excluded], select MTR↔GMB). Unverified, expired, or gap schemes are excluded (NLB internal, non-AMS GMB, MTR↔bus/AEL, kaito, Ferry).',
              ),
              SizedBox(height: 12),
              Text(
                'Alighting & ETA Semantics',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 4),
              Text(
                'Estimated arrival (est. HH:MM) = catchable boarding ETA or departure + modelled in-vehicle time. Alighting-stop next-bus lists are never shown as your bus arrival. Stale ETAs are never used to filter departures.',
              ),
              SizedBox(height: 12),
              Text(
                'MTR Exit Coordinates',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 4),
              Text(
                kMtrExitAttribution,
                key: Key('planner_mtr_exit_attribution'),
              ),
              SizedBox(height: 12),
              Text(
                'Route Geometry',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 4),
              Text(
                kRouteShapeAttribution,
                key: Key('planner_route_shape_attribution'),
              ),
            ],
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<DisruptionSnapshot?> _refreshDisruptions() async {
    final coord = widget.disruptionCoordinator;
    if (coord == null) return null;
    final snap = await coord.refresh();
    if (mounted) {
      setState(() => _disruptionSnapshot = snap);
    }
    return snap;
  }

  DisruptionOverlay _effectiveOverlay(DisruptionSnapshot? snap) {
    final liveNotices = snap?.overlay.notices ?? const <DisruptionNotice>[];
    final extraNotices = widget.disruptionOverlay.notices;
    if (liveNotices.isEmpty) return widget.disruptionOverlay;
    if (extraNotices.isEmpty) return snap!.overlay;
    return DisruptionOverlay(notices: [...liveNotices, ...extraNotices]);
  }

  @override
  void dispose() {
    _stopEtaRefreshTimer();
    _reminderController.removeListener(_onReminderChanged);
    if (widget.reminderController == null) {
      _reminderController.dispose();
    }
    WidgetsBinding.instance.removeObserver(this);
    if (widget.placeSearchService == null) {
      _placeSearchService.dispose();
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant JourneyPlannerScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.externalEndpointSeq != oldWidget.externalEndpointSeq) {
      setState(() {
        if (widget.externalOrigin != null) {
          _origin = widget.externalOrigin;
          _originPlace = null;
        } else if (widget.externalOriginPlace != null) {
          _origin = null;
          _originPlace = widget.externalOriginPlace;
        }
        if (widget.externalDestination != null) {
          _destination = widget.externalDestination;
          _destinationPlace = null;
        } else if (widget.externalDestinationPlace != null) {
          _destination = null;
          _destinationPlace = widget.externalDestinationPlace;
        }
        _error = null;
      });
    }
  }

  Future<RoutingGraph> _getGraph() async {
    final version = widget.databaseManager.currentVersionInfo.dataVersion;
    if (_cachedGraph != null && (_cachedVersion == version || widget.initialGraph != null)) {
      return _cachedGraph!;
    }
    final loaded = await loadRoutingGraphFromDb(widget.databaseManager.database);
    final exits = await loadMtrExitsSafely(widget.databaseManager.database);
    final penalties = await loadWalkPenaltiesSafely(widget.databaseManager.database);
    _cachedGraph = loaded;
    _mtrExitsByStation = exits;
    _walkPenalties = penalties;
    _cachedVersion = version;
    return loaded;
  }

  VenueAnchor _stopToAnchor(TransitStop stop, String role) {
    return VenueAnchor.centroid(
      id: '$role:${stop.stopUid}',
      nameEn: stop.nameEn.isNotEmpty ? stop.nameEn : stop.stopUid,
      nameZh: stop.nameZh.isNotEmpty ? stop.nameZh : null,
      lat: stop.lat,
      lon: stop.lon,
    );
  }

  VenueAnchor? _resolveEndpointAnchor({required bool isOrigin}) {
    final stop = isOrigin ? _origin : _destination;
    final place = isOrigin ? _originPlace : _destinationPlace;
    final role = isOrigin ? 'orig' : 'dest';
    if (stop != null) return _stopToAnchor(stop, role);
    if (place != null) return place.toVenueAnchor(role);
    return null;
  }

  void _swapEndpoints() {
    setState(() {
      final tmpStop = _origin;
      final tmpPlace = _originPlace;
      _origin = _destination;
      _originPlace = _destinationPlace;
      _destination = tmpStop;
      _destinationPlace = tmpPlace;
    });
  }

  Future<void> _pickStop({required bool isOrigin}) async {
    final picked = await showUnifiedPlaceStopPicker(
      context,
      repository: widget.repository,
      placeSearchService: _placeSearchService,
      title: isOrigin ? 'Select Origin Stop or Place' : 'Select Destination Stop or Place',
    );
    if (picked == null || !mounted) return;
    setState(() {
      switch (picked) {
        case StopSelection(:final stop):
          if (isOrigin) {
            _origin = stop;
            _originPlace = null;
          } else {
            _destination = stop;
            _destinationPlace = null;
          }
        case PlaceSelection(:final place):
          if (isOrigin) {
            _origin = null;
            _originPlace = place;
          } else {
            _destination = null;
            _destinationPlace = place;
          }
      }
      _error = null;
    });
  }

  Future<void> _pickDateTime() async {
    final pickedDate = await showDatePicker(
      context: context,
      initialDate: _departureTime,
      firstDate: DateTime(2025, 1, 1),
      lastDate: DateTime(2030, 12, 31),
    );
    if (pickedDate == null || !mounted) return;
    final pickedTime = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_departureTime),
    );
    if (!mounted) return;
    setState(() {
      _departureTime = DateTime(
        pickedDate.year,
        pickedDate.month,
        pickedDate.day,
        pickedTime?.hour ?? _departureTime.hour,
        pickedTime?.minute ?? _departureTime.minute,
      );
    });
  }

  Future<void> _planJourney() async {
    final origAnchor = _resolveEndpointAnchor(isOrigin: true);
    final destAnchor = _resolveEndpointAnchor(isOrigin: false);
    if (origAnchor == null || destAnchor == null) {
      setState(() => _error = 'Please pick both an origin and destination stop or place.');
      return;
    }

    final gen = ++_planGen;
    setState(() {
      _planning = true;
      _error = null;
      _legEtas.clear();
      _enrichingEta = false;
    });

    try {
      final results = await Future.wait([
        _getGraph(),
        _refreshDisruptions(),
        _refreshTyphoonWarning(),
      ]);
      if (!mounted || gen != _planGen) return;
      final graph = results[0] as RoutingGraph;
      final snap = results[1] as DisruptionSnapshot?;
      final query = RoutingQuery(
        origin: origAnchor,
        destination: destAnchor,
        departureTime: _departureTime,
        isPublicHoliday: _isPublicHoliday,
        fareProfile: _fareProfile,
        disruptionOverlay: _effectiveOverlay(snap),
        config: RoutingConfig(
          walkSpeedMps: _walkSpeedMps,
          badWeather: _badWeather,
        ),
      );

      // Run in a background isolate on large live-scale graphs to keep UI jank-free.
      final RoutingResult res;
      if (graph.stops.length > 200) {
        final pen = _walkPenalties;
        res = await planInIsolate((graph, query, pen));
      } else {
        res = JourneyRouter(graph, walkPenalties: _walkPenalties).plan(query);
      }

      if (!mounted || gen != _planGen) return;
      setState(() {
        _result = res;
        _planning = false;
      });

      // Live ETA enrichment runs asynchronously after offline results render (never blocks!).
      if (widget.enableEtaEnrichment && res.itineraries.isNotEmpty) {
        _enrichTopItineraries(res.itineraries, gen);
        _startEtaRefreshTimer();
      } else {
        _stopEtaRefreshTimer();
      }
    } catch (e, st) {
      debugPrint('[JourneyPlanner] planning failed: $e\n$st');
      if (!mounted || gen != _planGen) return;
      setState(() {
        _planning = false;
        _error = 'Unable to calculate routes right now. Please try again.';
      });
    }
  }

  String _etaKey(TransitLeg leg) => '${leg.routeUid}@${leg.fromStopUid}';

  Future<void> _enrichTopItineraries(
    List<JourneyItinerary> itineraries,
    int gen,
  ) async {
    if (_enrichingEta) return;
    final graph = _cachedGraph;
    final queryByKey = <String, EtaQuery>{};
    for (final it in itineraries) {
      for (final leg in it.transitLegs) {
        final key = _etaKey(leg);
        if (queryByKey.containsKey(key)) continue;
        final stop = graph?.stops[leg.fromStopUid];
        final route = graph?.routes[leg.routeUid];
        final stopCode = stop?.stopCode ?? leg.fromStopUid.split(':').last;
        final supportsEta = leg.operatorCode != 'LRTFeeder' &&
            (leg.operatorCode != 'FERRY' ||
                isFerryEtaSupported(
                  leg.routeCode,
                  leg.bound,
                  stopCode: stopCode,
                )) &&
            (leg.operatorCode != 'TRAM' || isTramEtaSupported(stopCode));
        queryByKey[key] = EtaQuery(
          operatorCode: leg.operatorCode,
          routeCode: leg.routeCode,
          bound: leg.bound,
          stopCode: stopCode,
          stopUid: leg.fromStopUid,
          svcType: route?.svcType ?? '1',
          hasEta: supportsEta,
          seq: leg.fromSeq,
          origEn: route?.origEn ?? '',
          destEn: route?.destEn ?? '',
          origZh: route?.origZh ?? '',
          destZh: route?.destZh ?? '',
        );
      }
    }
    if (queryByKey.isEmpty) return;
    if (mounted && gen == _planGen) setState(() => _enrichingEta = true);

    final keys = queryByKey.keys.toList(growable: false);
    final queries = keys.map((k) => queryByKey[k]!).toList(growable: false);
    try {
      final results = await widget.etaCoordinator.fetchBatch(queries);
      if (!mounted || gen != _planGen) return;
      final coord = widget.disruptionCoordinator;
      if (coord != null) {
        for (var i = 0; i < queries.length; i++) {
          final q = queries[i];
          final r = results[i];
          final op = q.operatorCode.toUpperCase();
          if (op == 'MTR' || op == 'AEL') {
            final delayed = r.entries.any((e) => e.isDelayed) ||
                (r.message?.toLowerCase().contains('service delayed') ?? false);
            if (delayed) {
              coord.recordMtrDelaySignal(
                lineCode: q.routeCode,
                operatorCode: op,
                isDelay: true,
              );
            }
          }
        }
      }
      setState(() {
        for (var i = 0; i < keys.length; i++) {
          final incoming = results[i];
          final existing = _legEtas[keys[i]];
          // Keep last good ETA on transient error so age grows instead of blanking.
          if (incoming.status == EtaStatus.error &&
              existing != null &&
              existing.entries.isNotEmpty) {
            continue;
          }
          _legEtas[keys[i]] = incoming;
        }
        if (coord != null) {
          _disruptionSnapshot = coord.currentSnapshot;
        }
        _enrichingEta = false;
      });
    } catch (_) {
      // Fault-isolated: offline journey results stay completely usable.
      if (mounted && gen == _planGen) setState(() => _enrichingEta = false);
    }
  }

  static String _fmtTime(DateTime dt) {
    final d = '${dt.month.toString().padLeft(2, '0')}/${dt.day.toString().padLeft(2, '0')}';
    final t = '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
    return '$d $t';
  }

  static String _stopDisplay(TransitStop? stop, String placeholder) {
    if (stop == null) return placeholder;
    if (stop.nameZh.isNotEmpty && stop.nameEn.isNotEmpty) {
      return '${stop.nameEn} · ${stop.nameZh}';
    }
    return stop.nameEn.isNotEmpty ? stop.nameEn : stop.nameZh;
  }

  Future<void> _refreshTyphoonWarning() async {
    final svc = widget.typhoonWarningService;
    if (svc == null) return;
    final state = await svc.fetchWarningSummary();
    if (!mounted) return;
    setState(() => _typhoonWarning = state);
  }

  String? _deriveLastSailingTime(RoutingGraph? graph, JourneyItinerary itin) {
    if (graph == null) return null;
    final hkt = toHktWallClock(_departureTime.toUtc());
    final date = DateTime.utc(hkt.year, hkt.month, hkt.day);
    final List<String> priorityTags;
    if (_isPublicHoliday || date.weekday == DateTime.sunday) {
      priorityTags = const ['PH', 'SUN_PH', 'SUNDAY', 'SUN', 'WK_SUN', 'HOL', 'ALL'];
    } else if (date.weekday == DateTime.saturday) {
      priorityTags = const ['SAT', 'SATURDAY', 'WK_SAT', 'ALL'];
    } else {
      priorityTags = const ['WK', 'WEEKDAY', 'MON_FRI', 'ALL'];
    }

    for (final leg in itin.legs) {
      if (leg is! TransitLeg || leg.operatorCode.toUpperCase() != 'FERRY') continue;
      final rows = graph.firstLastByRoute[leg.routeUid];
      if (rows == null || rows.isEmpty) continue;
      List<RoutingFirstLast> matching = const [];
      for (final tag in priorityTags) {
        matching = rows.where((r) => r.dayType.trim().toUpperCase() == tag).toList(growable: false);
        if (matching.isNotEmpty) break;
      }
      if (matching.isEmpty) matching = rows;
      for (final r in matching) {
        final raw = r.lastTime.trim();
        if (raw.isEmpty) continue;
        final parts = raw.split(':');
        if (parts.length >= 2) {
          final h = int.tryParse(parts[0]);
          final m = int.tryParse(parts[1]);
          if (h != null && m != null) {
            if (h >= 24) {
              final nh = (h % 24).toString().padLeft(2, '0');
              final nm = m.toString().padLeft(2, '0');
              return '$nh:$nm (+1d) HKT';
            }
            return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')} HKT';
          }
        }
        final hhmm = raw.length >= 5 ? raw.substring(0, 5) : raw;
        return '$hhmm HKT';
      }
    }
    return null;
  }

  Widget _buildFavouritesBar(AppPreferencesController? prefs) {
    if (prefs == null) return const SizedBox.shrink();
    final home = prefs.homeStop;
    final favStops = prefs.favouriteStops;
    if (home == null && favStops.isEmpty) return const SizedBox.shrink();

    void applyAsDestination(FavouriteStop fav) {
      final matched = _cachedGraph?.stops[fav.stopUid];
      if (matched == null && (fav.lat == null || fav.lon == null)) {
        setState(() {
          _error = 'Saved stop "${fav.displayName}" is missing coordinates. Re-open it from Search/ETA to update.';
        });
        return;
      }
      final stop = matched != null
          ? TransitStop(
              stopUid: matched.stopUid,
              operatorCode: matched.operatorCode,
              mode: matched.mode,
              stopCode: fav.stopCode ?? '',
              nameZh: matched.nameZh,
              nameEn: matched.nameEn,
              lat: matched.lat,
              lon: matched.lon,
            )
          : TransitStop(
              stopUid: fav.stopUid,
              operatorCode: fav.operatorCode,
              mode: fav.mode,
              stopCode: fav.stopCode ?? '',
              nameZh: fav.nameZh,
              nameEn: fav.nameEn,
              lat: fav.lat!,
              lon: fav.lon!,
            );
      setState(() {
        _error = null;
        _destination = stop;
        _destinationPlace = null;
      });
    }

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          if (home != null)
            ActionChip(
              key: const Key('planner_home_chip'),
              avatar: const Icon(Icons.home, size: 16),
              label: Text('Home · ${home.displayName}'),
              onPressed: () => applyAsDestination(home),
            ),
          for (final fav in favStops.take(4))
            if (fav.stopUid != home?.stopUid)
              ActionChip(
                key: Key('planner_fav_stop_${fav.stopUid}'),
                avatar: const Icon(Icons.star, size: 16),
                label: Text(fav.displayName),
                onPressed: () => applyAsDestination(fav),
              ),
        ],
      ),
    );
  }

  Widget _buildTyphoonBanner() {
    final w = _typhoonWarning;
    if (w.isUnavailable) {
      return Container(
        key: const Key('planner_typhoon_unavailable_note'),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(0xFFF1F5F9),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: const Color(0xFFCBD5E1)),
        ),
        child: const Text(
          'HKO warning status unavailable (offline or timeout). Verify ferry/weather conditions before travel.',
          style: TextStyle(fontSize: 11, color: Color(0xFF475569)),
        ),
      );
    }
    if (!w.hasAnyAdvisory) return const SizedBox.shrink();
    final isSevere = w.isT8OrAbove;
    return Container(
      key: const Key('planner_typhoon_banner'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: isSevere ? const Color(0xFFFEF2F2) : const Color(0xFFFFFBEB),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: isSevere ? const Color(0xFFFCA5A5) : const Color(0xFFFCD34D),
        ),
      ),
      child: Wrap(
        spacing: 6,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Icon(
            Icons.warning_amber_rounded,
            size: 18,
            color: isSevere ? const Color(0xFFB91C1C) : const Color(0xFFB45309),
          ),
          Text(
            isSevere
                ? 'T8+ Island-Return Advisory · ${w.shortLabel}: ferry legs demoted below sheltered routes.'
                : 'Weather Advisory · ${w.shortLabel}',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: isSevere ? const Color(0xFF991B1B) : const Color(0xFF92400E),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final evalNow = widget.disruptionCoordinator?.currentNow ?? DateTime.now().toUtc();
    final activeIncidents = _disruptionSnapshot?.activeAt(evalNow) ??
        const <TrafficIncident>[];
    final prefs = AppPreferencesScope.maybeOf(context);
    final activeGraph = _cachedGraph ?? widget.initialGraph;
    final departNow = _isDepartNow;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Journey Planner'),
        actions: [
          if (prefs != null)
            IconButton(
              key: const Key('planner_toggle_large_text_button'),
              tooltip: prefs.largeTextMode
                  ? 'Disable Large Text Mode'
                  : 'Enable Large Text Mode (JoyYou default)',
              onPressed: () async {
                final next = !prefs.largeTextMode;
                await prefs.setLargeTextMode(next);
                if (!mounted) return;
                if (next && !_userOverrodeFareProfile) {
                  setState(() => _fareProfile = FareProfile.joyYou);
                  if (_resolveEndpointAnchor(isOrigin: true) != null &&
                      _resolveEndpointAnchor(isOrigin: false) != null) {
                    _planJourney();
                  }
                }
              },
              icon: Icon(
                prefs.largeTextMode ? Icons.format_size : Icons.text_fields,
                color: prefs.largeTextMode
                    ? const Color(0xFFFDE68A)
                    : Colors.white,
              ),
            ),
          IconButton(
            key: const Key('planner_info_button'),
            tooltip: 'Fare, BBI & ETA notes',
            onPressed: _showInfoDialog,
            icon: const Icon(Icons.info_outline),
          ),
          if (_enrichingEta)
            const Padding(
              padding: EdgeInsets.only(right: 16),
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              ),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 108),
        children: [
          _buildInputCard(),
          _buildFavouritesBar(prefs),
          if (_typhoonWarning.hasAnyAdvisory || _typhoonWarning.isUnavailable) ...[
            const SizedBox(height: 8),
            _buildTyphoonBanner(),
          ],
          if (activeIncidents.isNotEmpty) ...[
            const SizedBox(height: 10),
            _DisruptionSummaryBanner(
              incidents: activeIncidents,
              attributionText: _disruptionSnapshot?.attributionText ??
                  DisruptionSnapshot.defaultAttributionText,
            ),
            const SizedBox(height: 10),
          ] else
            const SizedBox(height: 12),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Row(
                key: const Key('planner_error_banner'),
                children: [
                  Expanded(
                    child: Text(
                      _error!,
                      style: const TextStyle(
                        color: Color(0xFF991B1B),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton(
                    key: const Key('planner_error_retry_button'),
                    onPressed: _planning ? null : _planJourney,
                    child: const Text('Retry'),
                  ),
                ],
              ),
            ),
          if (_planning)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 28),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (result == null)
            const Card(
              child: Padding(
                padding: EdgeInsets.all(18),
                child: Text(
                  'Pick an origin and destination stop to compute offline Tier-A routes. Live ETAs enrich top options automatically when online.',
                  style: TextStyle(color: Color(0xFF475569)),
                ),
              ),
            )
          else ...[
            if (result.itineraries.isEmpty)
              const Card(
                child: Padding(
                  padding: EdgeInsets.all(18),
                  child: Text(
                    'No primary route found for the selected stops and time.',
                    style: TextStyle(color: Color(0xFF475569)),
                  ),
                ),
              )
            else ...[
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    'Top Options (${result.itineraries.length})'
                    '${result.itineraries.any((i) => i.fareProfile == FareProfile.joyYou) ? ' · JoyYou (\$2/20%)' : ''}'
                    ' · ${(result.stats.elapsedMicros / 1000).toStringAsFixed(1)} ms',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF475569),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ...(() {
                final entries = [
                  for (var idx = 0; idx < result.itineraries.length; idx++)
                    (
                      idx: idx,
                      itin: result.itineraries[idx],
                      adv: evaluateTyphoonReturn(
                        itinerary: result.itineraries[idx],
                        warning: _typhoonWarning,
                        lastSailingTime: _deriveLastSailingTime(
                          activeGraph,
                          result.itineraries[idx],
                        ),
                      ),
                    ),
                ];
                entries.sort((a, b) {
                  if (_typhoonWarning.isT8OrAbove &&
                      a.adv.isDemoted != b.adv.isDemoted) {
                    return a.adv.isDemoted ? 1 : -1;
                  }
                  int walkSec(JourneyItinerary it) => it.legs
                      .whereType<WalkLeg>()
                      .fold<int>(0, (s, l) => s + l.durationSec);
                  switch (_rankMode) {
                    case PlannerRankMode.fastest:
                      final c = a.itin.totalTimeSec
                          .compareTo(b.itin.totalTimeSec);
                      return c != 0 ? c : a.idx.compareTo(b.idx);
                    case PlannerRankMode.cheapest:
                      final af = a.itin.totalFareCents ?? 999999;
                      final bf = b.itin.totalFareCents ?? 999999;
                      final c = af.compareTo(bf);
                      return c != 0
                          ? c
                          : a.itin.totalTimeSec.compareTo(b.itin.totalTimeSec);
                    case PlannerRankMode.fewestTransfers:
                      final c = a.itin.transfers.compareTo(b.itin.transfers);
                      return c != 0
                          ? c
                          : a.itin.totalTimeSec.compareTo(b.itin.totalTimeSec);
                    case PlannerRankMode.leastWalking:
                      final c = walkSec(a.itin).compareTo(walkSec(b.itin));
                      return c != 0
                          ? c
                          : a.itin.totalTimeSec.compareTo(b.itin.totalTimeSec);
                  }
                });
                final remSt = _reminderController.state;
                return [
                  if (remSt.isActive || remSt.status == ReminderStatus.triggered)
                    Container(
                      key: const Key('active_reminder_banner'),
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 10),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: remSt.status == ReminderStatus.triggered
                            ? const Color(0xFFDCFCE7)
                            : const Color(0xFFEFF6FF),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: remSt.status == ReminderStatus.triggered
                              ? const Color(0xFF86EFAC)
                              : const Color(0xFF93C5FD),
                        ),
                      ),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        alignment: WrapAlignment.spaceBetween,
                        children: [
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                remSt.bannerMessage ??
                                    remSt.statusLabel ??
                                    'Reminder active',
                                key: const Key('active_reminder_banner_text'),
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: HopHkTheme.primaryInk,
                                ),
                              ),
                              if (remSt.transferCountdown != null)
                                Text(
                                  remSt.transferCountdown!,
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Color(0xFF334155),
                                  ),
                                ),
                              if (remSt.leaveByPlan != null)
                                Text(
                                  '${remSt.leaveByPlan!.formattedCountdown(_now())}'
                                  ' (${remSt.leaveByPlan!.sourceLabel})',
                                  key: const Key('active_leave_by_text'),
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Color(0xFF334155),
                                  ),
                                ),
                            ],
                          ),
                          TextButton.icon(
                            key: const Key('reminder_cancel_button'),
                            onPressed: () => _reminderController.cancel(),
                            icon: const Icon(Icons.close, size: 16),
                            label: const Text('Cancel'),
                          ),
                        ],
                      ),
                    ),
                  for (var i = 0; i < entries.length; i++) ...[
                    _ItineraryCard(
                      index: i + 1,
                      itinerary: entries[i].itin,
                      legEtas: _legEtas,
                      etaKeyFor: _etaKey,
                      graph: activeGraph,
                      now: _now(),
                      departureTime: _departureTime,
                      isPublicHoliday: _isPublicHoliday,
                      isDepartNow: departNow,
                      onShowInfo: _showInfoDialog,
                      typhoonAdvisory: entries[i].adv,
                      initiallyExpanded: i == 0,
                      mtrExitsByStation: _mtrExitsByStation,
                      walkSpeedMps: _walkSpeedMps,
                      targetLat: _destination?.lat,
                      targetLon: _destination?.lon,
                      leaveByBufferMin: _leaveByBufferMin,
                      onChangeLeaveByBuffer: (delta) {
                        setState(() {
                          _leaveByBufferMin =
                              (_leaveByBufferMin + delta).clamp(0, 30);
                        });
                      },
                      onRemindMe: (it) {
                        final tLegs = it.transitLegs;
                        if (tLegs.isEmpty) return;
                        final firstLeg = tLegs.first;
                        final targetStop = activeGraph?.stops[firstLeg.toStopUid];
                        final estArr = _departureTime.add(
                          Duration(seconds: firstLeg.waitSec + firstLeg.inVehicleSec),
                        );
                        DateTime? nextTransferDep;
                        if (tLegs.length >= 2) {
                          nextTransferDep = estArr.add(
                            Duration(seconds: tLegs[1].waitSec),
                          );
                        }
                        unawaited(
                          _reminderController.startAlightingReminder(
                            journeyId: it.signature,
                            mode: firstLeg.mode,
                            alightingStopName: firstLeg.toStopName,
                            targetLat: targetStop?.lat ?? 22.2819,
                            targetLon: targetStop?.lon ?? 114.1580,
                            estimatedArrival: estArr,
                            nextTransferDeparture: nextTransferDep,
                          ),
                        );
                      },
                      onSetLeaveByAlarm: (it) {
                        final tLegs = it.transitLegs;
                        if (tLegs.isEmpty) return;
                        final firstLeg = tLegs.first;
                        final eta = _legEtas[_etaKey(firstLeg)] ??
                            EtaResult(
                              operatorCode: firstLeg.operatorCode,
                              status: EtaStatus.scheduled,
                              entries: const [],
                              fetchedAt: _now(),
                              dataTimestamp: _now(),
                            );
                        unawaited(
                          _reminderController.updateLeaveByForEta(
                            eta: eta,
                            departureTime: _departureTime,
                            walkToStop: Duration(
                              seconds: it.legs.isNotEmpty && it.legs.first is WalkLeg
                                  ? (it.legs.first as WalkLeg).durationSec
                                  : 300,
                            ),
                            buffer: Duration(minutes: _leaveByBufferMin),
                            scheduleNotification: true,
                          ),
                        );
                      },
                    ),
                    const SizedBox(height: 10),
                  ],
                ];
              })(),
            ],
            if (result.fallbackItineraries.isNotEmpty)
              Card(
                key: const Key('planner_fallbacks_tile'),
                child: ExpansionTile(
                  title: Text(
                    'Fallback / Demoted Options (${result.fallbackItineraries.length})',
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                  ),
                  subtitle: const Text(
                    'Higher-fare, suspended, or short-walk-dominated options kept separate from primary results.',
                    style: TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                  ),
                  childrenPadding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                  children: [
                    for (var i = 0; i < result.fallbackItineraries.length; i++) ...[
                      _ItineraryCard(
                        index: i + 1,
                        itinerary: result.fallbackItineraries[i],
                        legEtas: _legEtas,
                        etaKeyFor: _etaKey,
                        graph: activeGraph,
                        now: _now(),
                        departureTime: _departureTime,
                        isPublicHoliday: _isPublicHoliday,
                        isDepartNow: departNow,
                        onShowInfo: _showInfoDialog,
                        mtrExitsByStation: _mtrExitsByStation,
                        walkSpeedMps: _walkSpeedMps,
                        targetLat: _destination?.lat,
                        targetLon: _destination?.lon,
                        isFallback: true,
                      ),
                      if (i + 1 < result.fallbackItineraries.length)
                        const SizedBox(height: 8),
                    ],
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const Key('planner_bbi_info_link'),
                  onPressed: _showInfoDialog,
                  icon: const Icon(Icons.info_outline, size: 16),
                  label: const Text('BBI, CC BY-SA & ETA notes'),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  String _endpointDisplay({required bool isOrigin, required String placeholder}) {
    final stop = isOrigin ? _origin : _destination;
    final place = isOrigin ? _originPlace : _destinationPlace;
    if (stop != null) return _stopDisplay(stop, placeholder);
    if (place != null) return place.displayName;
    return placeholder;
  }

  Widget _buildInputCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    children: [
                      _StopField(
                        key: const Key('planner_origin_field'),
                        icon: Icons.trip_origin,
                        iconColor: HopHkTheme.accentTeal,
                        label: _originPlace != null
                            ? 'Origin · Place (${_originPlace!.sourceLabel})'
                            : 'Origin',
                        value: _endpointDisplay(
                          isOrigin: true,
                          placeholder: 'Choose origin stop or place...',
                        ),
                        selected: _origin != null || _originPlace != null,
                        onTap: () => _pickStop(isOrigin: true),
                      ),
                      const SizedBox(height: 8),
                      _StopField(
                        key: const Key('planner_dest_field'),
                        icon: Icons.place,
                        iconColor: const Color(0xFFC62828),
                        label: _destinationPlace != null
                            ? 'Destination · Place (${_destinationPlace!.sourceLabel})'
                            : 'Destination',
                        value: _endpointDisplay(
                          isOrigin: false,
                          placeholder: 'Choose destination stop or place...',
                        ),
                        selected: _destination != null || _destinationPlace != null,
                        onTap: () => _pickStop(isOrigin: false),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                IconButton.outlined(
                  key: const Key('planner_swap_button'),
                  tooltip: 'Swap origin and destination',
                  onPressed: _swapEndpoints,
                  icon: const Icon(Icons.swap_vert),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                ActionChip(
                  key: const Key('planner_datetime_chip'),
                  avatar: const Icon(Icons.schedule, size: 16),
                  label: Text(_fmtTime(_departureTime)),
                  onPressed: _pickDateTime,
                ),
                FilterChip(
                  key: const Key('planner_holiday_chip'),
                  label: const Text('Public Holiday'),
                  selected: _isPublicHoliday,
                  onSelected: (v) => setState(() => _isPublicHoliday = v),
                ),
                DropdownButtonHideUnderline(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      border: Border.all(color: HopHkTheme.cardBorder),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: DropdownButton<double>(
                      key: const Key('planner_walk_speed_dropdown'),
                      value: const [0.6, 0.8, 1.0, 1.2, 1.5, 1.6, 1.8, 2.0]
                              .contains(_walkSpeedMps)
                          ? _walkSpeedMps
                          : AppPreferencesController.defaultWalkSpeedMps,
                      isDense: true,
                      items: const [
                        DropdownMenuItem(value: 0.6, child: Text('0.6 m/s')),
                        DropdownMenuItem(value: 0.8, child: Text('0.8 m/s')),
                        DropdownMenuItem(value: 1.0, child: Text('1.0 m/s')),
                        DropdownMenuItem(value: 1.2, child: Text('1.2 m/s')),
                        DropdownMenuItem(value: 1.5, child: Text('1.5 m/s')),
                        DropdownMenuItem(value: 1.6, child: Text('1.6 m/s')),
                        DropdownMenuItem(value: 1.8, child: Text('1.8 m/s')),
                        DropdownMenuItem(value: 2.0, child: Text('2.0 m/s')),
                      ],
                      onChanged: (v) {
                        if (v == null) return;
                        setState(() {
                          _walkSpeedMps = v;
                          _userOverrodeWalkSpeed = true;
                        });
                        final prefs = AppPreferencesScope.maybeOf(context);
                        if (prefs != null) {
                          unawaited(prefs.setWalkSpeedMps(v));
                        }
                        if (_result != null &&
                            (_origin != null || _originPlace != null) &&
                            (_destination != null || _destinationPlace != null)) {
                          unawaited(_planJourney());
                        }
                      },
                    ),
                  ),
                ),
                ChoiceChip(
                  key: const Key('planner_fare_adult_chip'),
                  label: const Text('Adult'),
                  selected: _fareProfile == FareProfile.adult,
                  onSelected: (selected) {
                    if (!selected || _fareProfile == FareProfile.adult) return;
                    setState(() {
                      _fareProfile = FareProfile.adult;
                      _userOverrodeFareProfile = true;
                    });
                    if (_resolveEndpointAnchor(isOrigin: true) != null &&
                        _resolveEndpointAnchor(isOrigin: false) != null) {
                      _planJourney();
                    }
                  },
                ),
                ChoiceChip(
                  key: const Key('planner_fare_joyyou_chip'),
                  label: Text(
                    HopHkTheme.isLargeText(context) ? 'JoyYou\n(\$2/20%)' : 'JoyYou (\$2/20%)',
                    textAlign: TextAlign.center,
                  ),
                  selected: _fareProfile == FareProfile.joyYou,
                  onSelected: (selected) {
                    if (!selected || _fareProfile == FareProfile.joyYou) return;
                    setState(() {
                      _fareProfile = FareProfile.joyYou;
                      _userOverrodeFareProfile = true;
                    });
                    if (_resolveEndpointAnchor(isOrigin: true) != null &&
                        _resolveEndpointAnchor(isOrigin: false) != null) {
                      _planJourney();
                    }
                  },
                ),
              ],
            ),
            const SizedBox(height: 10),
            FilledButton.icon(
              key: const Key('planner_go_button'),
              style: FilledButton.styleFrom(
                backgroundColor: HopHkTheme.primaryInk,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 12),
              ),
              onPressed: _planning ? null : _planJourney,
              icon: const Icon(Icons.directions),
              label: const Text('Plan Journey'),
            ),
            const SizedBox(height: 10),
            Wrap(
              key: const Key('planner_ranking_chips'),
              spacing: 8,
              runSpacing: 6,
              children: [
                ChoiceChip(
                  key: const Key('planner_rank_fastest'),
                  label: const Text('最快'),
                  selected: _rankMode == PlannerRankMode.fastest,
                  onSelected: (s) {
                    if (s) setState(() => _rankMode = PlannerRankMode.fastest);
                  },
                ),
                ChoiceChip(
                  key: const Key('planner_rank_cheapest'),
                  label: const Text('最平'),
                  selected: _rankMode == PlannerRankMode.cheapest,
                  onSelected: (s) {
                    if (s) setState(() => _rankMode = PlannerRankMode.cheapest);
                  },
                ),
                ChoiceChip(
                  key: const Key('planner_rank_transfers'),
                  label: const Text('少轉車'),
                  selected: _rankMode == PlannerRankMode.fewestTransfers,
                  onSelected: (s) {
                    if (s) {
                      setState(
                        () => _rankMode = PlannerRankMode.fewestTransfers,
                      );
                    }
                  },
                ),
                ChoiceChip(
                  key: const Key('planner_rank_walk'),
                  label: const Text('少步行'),
                  selected: _rankMode == PlannerRankMode.leastWalking,
                  onSelected: (s) {
                    if (s) {
                      setState(() => _rankMode = PlannerRankMode.leastWalking);
                    }
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _StopField extends StatelessWidget {
  const _StopField({
    super.key,
    required this.icon,
    required this.iconColor,
    required this.label,
    required this.value,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final Color iconColor;
  final String label;
  final String value;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final large = HopHkTheme.isLargeText(context);
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: 10,
          vertical: large ? 12 : 9,
        ),
        decoration: BoxDecoration(
          border: Border.all(color: HopHkTheme.cardBorder),
          borderRadius: BorderRadius.circular(10),
          color: HopHkTheme.surfaceBg,
        ),
        child: Row(
          children: [
            Icon(icon, size: 18, color: iconColor),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: const TextStyle(fontSize: 10, color: Color(0xFF64748B)),
                  ),
                  Text(
                    value,
                    maxLines: large ? null : 1,
                    overflow: large ? null : TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                      color: selected ? HopHkTheme.primaryInk : const Color(0xFF64748B),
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

class _ItineraryCard extends StatelessWidget {
  const _ItineraryCard({
    required this.index,
    required this.itinerary,
    required this.legEtas,
    required this.etaKeyFor,
    required this.departureTime,
    required this.isPublicHoliday,
    required this.isDepartNow,
    required this.onShowInfo,
    this.graph,
    this.now,
    this.typhoonAdvisory,
    this.initiallyExpanded = false,
    this.isFallback = false,
    this.leaveByBufferMin = 3,
    this.onChangeLeaveByBuffer,
    this.onRemindMe,
    this.onSetLeaveByAlarm,
    this.mtrExitsByStation = const {},
    this.walkSpeedMps = AppPreferencesController.defaultWalkSpeedMps,
    this.targetLat,
    this.targetLon,
  });

  final int index;
  final JourneyItinerary itinerary;
  final Map<String, EtaResult> legEtas;
  final String Function(TransitLeg) etaKeyFor;
  final DateTime departureTime;
  final bool isPublicHoliday;
  final bool isDepartNow;
  final VoidCallback onShowInfo;
  final RoutingGraph? graph;
  final DateTime? now;
  final TyphoonItineraryAdvisory? typhoonAdvisory;
  final bool initiallyExpanded;
  final bool isFallback;
  final int leaveByBufferMin;
  final ValueChanged<int>? onChangeLeaveByBuffer;
  final ValueChanged<JourneyItinerary>? onRemindMe;
  final ValueChanged<JourneyItinerary>? onSetLeaveByAlarm;
  final Map<String, List<MtrExitPoint>> mtrExitsByStation;
  final double walkSpeedMps;
  final double? targetLat;
  final double? targetLon;

  @override
  Widget build(BuildContext context) {
    final isJoyYou = itinerary.fareProfile == FareProfile.joyYou;
    final fareText = itinerary.fareStatus == FareStatus.unknown || itinerary.totalFareCents == null
        ? 'Unknown fare'
        : (isJoyYou ? 'JoyYou ${itinerary.formattedFareLabel}' : itinerary.formattedFareLabel);
    final walkM = itinerary.totalWalkMeters.round();
    final transitLegs = itinerary.transitLegs;

    final etaEvals = evaluateItineraryEtas(
      itinerary: itinerary,
      legEtas: legEtas,
      etaKeyFor: etaKeyFor,
      departureTime: departureTime,
      isPublicHoliday: isPublicHoliday,
      isDepartNow: isDepartNow,
      graph: graph,
    );

    // At most 1 collapsed alert indicator (colour never alone: icon + Tooltip/label).
    final hasRedAlert = itinerary.isDisruptionDemoted ||
        itinerary.disruptionWarnings.isNotEmpty ||
        etaEvals.values.any((e) => e.serviceDot == ServiceDotStatus.disrupted);
    final hasAmberAlert = !hasRedAlert &&
        (itinerary.cautionBadges.isNotEmpty ||
            itinerary.isHigherFareFallback ||
            itinerary.isShortWalkDominated ||
            itinerary.isWalkRadiusFallback ||
            etaEvals.values.any((e) => e.isTight || e.serviceDot == ServiceDotStatus.nearLastService));
    final hasEndedAlert = !hasRedAlert &&
        !hasAmberAlert &&
        etaEvals.values.any((e) => e.serviceDot == ServiceDotStatus.ended);

    final alertTooltip = hasRedAlert
        ? (itinerary.disruptionWarnings.isNotEmpty
            ? itinerary.disruptionWarnings.first
            : 'Service disrupted / suspended')
        : hasAmberAlert
            ? (etaEvals.values.any((e) => e.isTight)
                ? 'Tight connection (<2 min)'
                : itinerary.cautionBadges.isNotEmpty
                    ? itinerary.cautionBadges.first
                    : 'Caution / near last service')
            : hasEndedAlert
                ? 'Outside service hours'
                : null;

    return Card(
      color: isFallback ? const Color(0xFFF8FAFC) : Colors.white,
      child: ExpansionTile(
        initiallyExpanded: initiallyExpanded,
        tilePadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        title: Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              '#$index  ${_fmtDuration(itinerary.totalTimeSec)}',
              style: const TextStyle(
                fontWeight: FontWeight.w800,
                fontSize: 15,
                color: HopHkTheme.primaryInk,
              ),
            ),
            _MiniTag(
              label: fareText,
              bg: itinerary.totalFareCents == null ? const Color(0xFFFEF3C7) : const Color(0xFFECFDF5),
              fg: itinerary.totalFareCents == null ? const Color(0xFF92400E) : const Color(0xFF065F46),
            ),
            if (itinerary.usesCommunityBbi)
              InkWell(
                key: const Key('itinerary_wiki_bbi_chip'),
                onTap: onShowInfo,
                borderRadius: BorderRadius.circular(6),
                child: const _MiniTag(
                  label: 'Wiki BBI ⓘ',
                  bg: Color(0xFFEDE9FE),
                  fg: Color(0xFF5B21B6),
                ),
              ),
            if (typhoonAdvisory != null && typhoonAdvisory!.isShelteredFallback)
              const _MiniTag(
                label: 'Sheltered fallback',
                bg: Color(0xFFDCFCE7),
                fg: Color(0xFF166534),
              ),
            if (typhoonAdvisory != null && typhoonAdvisory!.isDemoted)
              const _MiniTag(
                label: 'Demoted: ferry risk',
                bg: Color(0xFFFEE2E2),
                fg: Color(0xFF991B1B),
              ),
          ],
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (typhoonAdvisory != null && typhoonAdvisory!.warnings.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    typhoonAdvisory!.warnings.join(' · '),
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF991B1B),
                    ),
                  ),
                ),
              ],
              // Compact route-badge chain (wraps cleanly at 360dp large-text).
              Wrap(
                spacing: 4,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (var i = 0; i < transitLegs.length; i++) ...[
                    OperatorRouteBadge(
                      operatorCode: transitLegs[i].operatorCode,
                      routeCode: transitLegs[i].routeCode,
                      compact: true,
                    ),
                    if (i + 1 < transitLegs.length)
                      const Icon(Icons.chevron_right, size: 16, color: Color(0xFF64748B)),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 10,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Semantics(
                    label: 'Walk $walkM meters',
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.directions_walk, size: 15, color: Color(0xFF475569)),
                        const SizedBox(width: 2),
                        Text(
                          '${walkM}m',
                          style: const TextStyle(fontSize: 12, color: Color(0xFF475569), fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                  if (itinerary.transfers > 0)
                    Semantics(
                      label: '${itinerary.transfers} transfers',
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.swap_horiz, size: 15, color: Color(0xFF475569)),
                          const SizedBox(width: 2),
                          Text(
                            '${itinerary.transfers}',
                            style: const TextStyle(fontSize: 12, color: Color(0xFF475569), fontWeight: FontWeight.w600),
                          ),
                        ],
                      ),
                    ),
                  if (alertTooltip != null)
                    Tooltip(
                      message: alertTooltip,
                      child: Semantics(
                        label: alertTooltip,
                        child: Icon(
                          hasRedAlert
                              ? Icons.error_outline
                              : hasAmberAlert
                                  ? Icons.warning_amber_rounded
                                  : Icons.schedule_outlined,
                          key: const Key('itinerary_alert_icon'),
                          size: 16,
                          color: hasRedAlert
                              ? const Color(0xFFB91C1C)
                              : hasAmberAlert
                                  ? const Color(0xFFB45309)
                                  : const Color(0xFF475569),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        children: [
          const Divider(height: 12),
          for (var i = 0; i < itinerary.legs.length; i++)
            _buildTimelineLeg(
              context,
              itinerary.legs[i],
              etaEvals: etaEvals,
              isLast: i + 1 == itinerary.legs.length,
              nextLeg: i + 1 < itinerary.legs.length ? itinerary.legs[i + 1] : null,
            ),
          const SizedBox(height: 8),
          _buildFareBreakdown(itinerary),
          if (onRemindMe != null || onSetLeaveByAlarm != null) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (onRemindMe != null)
                  OutlinedButton.icon(
                    key: const Key('itinerary_remind_me_button'),
                    onPressed: () => onRemindMe!(itinerary),
                    icon: const Icon(Icons.notifications_active_outlined, size: 16),
                    label: const Text('Remind me'),
                  ),
                if (onSetLeaveByAlarm != null) ...[
                  if (onChangeLeaveByBuffer != null)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                          onPressed: leaveByBufferMin > 0
                              ? () => onChangeLeaveByBuffer!(-1)
                              : null,
                          icon: const Icon(Icons.remove_circle_outline, size: 16),
                        ),
                        Text(
                          'Buf ${leaveByBufferMin}m',
                          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                          onPressed: leaveByBufferMin < 30
                              ? () => onChangeLeaveByBuffer!(1)
                              : null,
                          icon: const Icon(Icons.add_circle_outline, size: 16),
                        ),
                      ],
                    ),
                  OutlinedButton.icon(
                    key: const Key('itinerary_leave_by_alarm_button'),
                    onPressed: () => onSetLeaveByAlarm!(itinerary),
                    icon: const Icon(Icons.alarm_add_outlined, size: 16),
                    label: const Text('Set leave-by alarm'),
                  ),
                ],
                const Text(
                  'GPS foreground · time fallback in background',
                  style: TextStyle(fontSize: 10, color: Color(0xFF64748B)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildFareBreakdown(JourneyItinerary it) {
    final legs = it.transitLegs;
    if (legs.isEmpty) return const SizedBox.shrink();
    final isJoyYou = it.fareProfile == FareProfile.joyYou;
    var totalBbiSavingCents = 0;
    for (final leg in legs) {
      if (leg.bbiAppliedCents <= 0) continue;
      if (leg.adultFareCents != null && leg.fareCents != null) {
        final counterfactual = (isJoyYou && !leg.concessionExcluded)
            ? computeJoyYouFareCents(leg.adultFareCents!)
            : leg.adultFareCents!;
        final saving = counterfactual - leg.fareCents!;
        if (saving > 0) totalBbiSavingCents += saving;
      } else {
        totalBbiSavingCents += leg.bbiAppliedCents;
      }
    }
    final joyYouExcludedReasons = <String>[];
    if (isJoyYou) {
      for (final leg in legs) {
        if (leg.deluxeConcessionExcluded) {
          joyYouExcludedReasons.add('${leg.routeCode} deluxe class');
        } else if (leg.operatorCode == 'AEL') {
          joyYouExcludedReasons.add('${leg.routeCode} Airport Express');
        } else if (leg.concessionExcluded) {
          joyYouExcludedReasons.add('${leg.routeCode} (excluded route)');
        }
      }
    }
    final totalText = it.fareStatus == FareStatus.unknown || it.totalFareCents == null
        ? 'Unknown fare'
        : 'HK\$${(it.totalFareCents! / 100).toStringAsFixed(1)}';

    return Container(
      key: const Key('itinerary_fare_breakdown'),
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Fare Breakdown',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: HopHkTheme.primaryInk,
            ),
          ),
          const SizedBox(height: 4),
          for (final leg in legs)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      '${leg.operatorCode} ${leg.routeCode}',
                      style: const TextStyle(fontSize: 11, color: Color(0xFF334155)),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      // Display actual paid final per-leg fare so sum(displayed legs) == total.
                      leg.fareKnown && leg.fareCents != null
                          ? 'HK\$${(leg.fareCents! / 100).toStringAsFixed(1)}'
                          : 'Unknown fare',
                      key: Key('fare_breakdown_leg_${leg.routeCode}'),
                      textAlign: TextAlign.end,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: leg.fareKnown && leg.fareCents != null
                            ? const Color(0xFF334155)
                            : const Color(0xFF92400E),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (totalBbiSavingCents > 0)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Wrap(
                spacing: 8,
                runSpacing: 2,
                alignment: WrapAlignment.spaceBetween,
                children: [
                  const Text(
                    'BBI saving',
                    style: TextStyle(fontSize: 11, color: Color(0xFF5B21B6)),
                  ),
                  Text(
                    'incl. BBI saving HK\$${(totalBbiSavingCents / 100).toStringAsFixed(1)}',
                    key: const Key('fare_breakdown_bbi'),
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF5B21B6),
                    ),
                  ),
                ],
              ),
            ),
          if (joyYouExcludedReasons.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                'JoyYou excluded: ${joyYouExcludedReasons.join(', ')}',
                key: const Key('fare_breakdown_joyyou_excluded'),
                style: const TextStyle(fontSize: 11, color: Color(0xFF9A3412)),
              ),
            ),
          const Divider(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 2,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Text(
                isJoyYou ? 'Total (JoyYou)' : 'Total (Adult)',
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: HopHkTheme.primaryInk,
                ),
              ),
              Text(
                totalText,
                key: const Key('fare_breakdown_total'),
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  color: it.totalFareCents == null
                      ? const Color(0xFF92400E)
                      : const Color(0xFF065F46),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _mtrExitChipLabel(TransitLeg tLeg, JourneyLeg? nextLeg) {
    final g = graph;
    if (g == null) return 'Exit (est.)';
    final alightingStop = g.stops[tLeg.toStopUid];
    if (alightingStop == null) return 'Exit (est.)';
    final code = WalkModel.normalizeRailStationCode(alightingStop);
    final exits = mtrExitsByStation[code] ?? const <MtrExitPoint>[];
    if (exits.isEmpty) return 'Exit (est.)';

    double? tgtLat;
    double? tgtLon;
    if (nextLeg is WalkLeg) {
      final dest = g.stops[nextLeg.toId];
      tgtLat = dest?.lat;
      tgtLon = dest?.lon;
    } else if (nextLeg is TransitLeg) {
      final nextOrigin = g.stops[nextLeg.fromStopUid];
      tgtLat = nextOrigin?.lat;
      tgtLon = nextOrigin?.lon;
    }
    tgtLat ??= targetLat;
    tgtLon ??= targetLon;
    if (tgtLat == null || tgtLon == null) return 'Exit (est.)';

    return recommendMtrExit(
      targetLat: tgtLat,
      targetLon: tgtLon,
      centroidLat: alightingStop.lat,
      centroidLon: alightingStop.lon,
      exits: exits,
      walkSpeedMps: walkSpeedMps,
    ).label;
  }

  Widget _buildTimelineLeg(
    BuildContext context,
    JourneyLeg leg, {
    required Map<String, LegEtaEvaluation> etaEvals,
    required bool isLast,
    JourneyLeg? nextLeg,
  }) {
    if (leg is WalkLeg) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 28,
              child: Column(
                children: [
                  Icon(
                    leg.isMtrInterchange
                        ? Icons.transfer_within_a_station
                        : Icons.directions_walk,
                    size: 18,
                    color: const Color(0xFF475569),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${leg.fromLabel} → ${leg.toLabel}',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 2,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '${leg.distanceMeters.round()}m · ${_fmtDuration(leg.durationSec)}',
                        style: const TextStyle(fontSize: 11, color: Color(0xFF475569)),
                      ),
                      if (leg.hardSlope)
                        const Tooltip(
                          message: 'Steep slope',
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.terrain, size: 14, color: Color(0xFF9A3412)),
                              SizedBox(width: 2),
                              Text('Steep', style: TextStyle(fontSize: 11, color: Color(0xFF9A3412))),
                            ],
                          ),
                        ),
                      if (leg.badWeatherApplied)
                        const Tooltip(
                          message: 'Wet weather walk factor',
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.umbrella, size: 14, color: Color(0xFF0369A1)),
                              SizedBox(width: 2),
                              Text('Rain', style: TextStyle(fontSize: 11, color: Color(0xFF0369A1))),
                            ],
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    final tLeg = leg as TransitLeg;
    final eval = etaEvals[etaKeyFor(tLeg)];
    final fromStop = graph?.stops[tLeg.fromStopUid];
    final toStop = graph?.stops[tLeg.toStopUid];
    final fromCode = (fromStop != null && fromStop.stopCode.isNotEmpty)
        ? ' (${fromStop.stopCode})'
        : '';
    final toCode = (toStop != null && toStop.stopCode.isNotEmpty)
        ? ' (${toStop.stopCode})'
        : '';
    final modeTag = tLeg.mode.isNotEmpty ? ' · ${tLeg.mode}' : '';
    final stopsCount = legStopCount(tLeg);

    final fareLabel = tLeg.fareKnown && tLeg.fareCents != null
        ? 'HK\$${(tLeg.fareCents! / 100).toStringAsFixed(1)}'
        : 'Unknown fare';
    final adultRef = tLeg.concessionApplied &&
            tLeg.adultFareCents != null &&
            tLeg.fareCents != null &&
            tLeg.fareCents! < tLeg.adultFareCents!
        ? ' (adult HK\$${(tLeg.adultFareCents! / 100).toStringAsFixed(1)})'
        : '';
    final bbiLabel = tLeg.bbiAppliedCents > 0
        ? ' -HK\$${(tLeg.bbiAppliedCents / 100).toStringAsFixed(1)}'
        : (tLeg.bbiRuleId != null && tLeg.fareCents == 0 ? ' free' : '');

    final dotStatus = eval?.serviceDot ?? ServiceDotStatus.inService;
    final usingLive = eval?.usingLiveEta ?? false;
    final estArrivalText = eval != null
        ? 'est. arrival ${formatHktHhMm(eval.estArrivalTimeUtc)}'
        : 'Ride ~${(tLeg.inVehicleSec / 60).ceil()}m';
    final estWaitMin = ((eval?.waitSec ?? tLeg.waitSec) / 60).ceil();

    final liveCountdown = (eval != null && eval.catchableEntries.isNotEmpty)
        ? eval.catchableEntries.take(2).map((e) => e.formattedCountdown).join(', ')
        : null;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Column(
            children: [
              OperatorRouteBadge(
                operatorCode: tLeg.operatorCode,
                routeCode: tLeg.routeCode,
                compact: true,
              ),
              if (!isLast)
                Container(
                  width: 3,
                  height: 28,
                  margin: const EdgeInsets.only(top: 4),
                  decoration: BoxDecoration(
                    color: HopHkTheme.operatorColor(tLeg.operatorCode).withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
            ],
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 3,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _ServiceStatusDot(status: dotStatus),
                    Text(
                      '$stopsCount stop${stopsCount == 1 ? '' : 's'}$modeTag',
                      style: const TextStyle(fontSize: 11, color: Color(0xFF475569), fontWeight: FontWeight.w600),
                    ),
                    if (tLeg.operatorCode == 'MTR' || tLeg.operatorCode == 'AEL')
                      Container(
                        key: Key('leg_mtr_exit_${tLeg.routeCode}'),
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF3C7),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          _mtrExitChipLabel(tLeg, nextLeg),
                          style: const TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFF92400E),
                          ),
                        ),
                      ),
                    if (tLeg.ferryVariantCode != null)
                      Container(
                        key: Key('ferry_variant_${tLeg.routeCode}_${tLeg.ferryVariantCode}'),
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(
                          color: tLeg.ferryVariantCode == 'FAST'
                              ? const Color(0xFF0284C7).withValues(alpha: 0.14)
                              : const Color(0xFF475569).withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          tLeg.ferryVariantCode == 'FAST' ? '快船' : '普通船',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            color: tLeg.ferryVariantCode == 'FAST'
                                ? const Color(0xFF0369A1)
                                : const Color(0xFF334155),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  '${tLeg.fromStopName}$fromCode → ${tLeg.toStopName}$toCode',
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                ),
                if (tLeg.deluxeFareCents != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      '豪華位 HK\$${(tLeg.deluxeFareCents! / 100).toStringAsFixed(1)}'
                      '${tLeg.deluxeConcessionExcluded ? ' · 不適用兩蚊兩折' : ''}',
                      key: Key('ferry_deluxe_fare_${tLeg.routeCode}'),
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFF64748B),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                if (tLeg.upperDeckFareCents != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      '上層 HK\$${(tLeg.upperDeckFareCents! / 100).toStringAsFixed(1)}',
                      key: Key('ferry_upper_fare_${tLeg.routeCode}'),
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFF64748B),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                const SizedBox(height: 3),
                Wrap(
                  spacing: 8,
                  runSpacing: 3,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    () {
                      final rawEta = legEtas[etaKeyFor(tLeg)];
                      final legStale = rawEta != null && isEtaTrustStale(rawEta, now: now);
                      final ageText = rawEta != null
                          ? '${etaSourceKindLabel(rawEta)} · ${formatEtaAgeLabel(etaAge(rawEta, now: now))}'
                          : 'Scheduled';
                      return Semantics(
                        label: usingLive ? 'Live ETA' : 'Static headway estimate',
                        child: Wrap(
                          spacing: 4,
                          runSpacing: 2,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Icon(
                              usingLive ? Icons.sensors : Icons.schedule,
                              key: Key(usingLive ? 'leg_icon_live' : 'leg_icon_static'),
                              size: 14,
                              color: legStale
                                  ? Colors.grey.shade500
                                  : (usingLive
                                      ? const Color(0xFF047857)
                                      : const Color(0xFF475569)),
                            ),
                            Text(
                              usingLive && liveCountdown != null
                                  ? liveCountdown
                                  : '~$estWaitMin min wait',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: legStale
                                    ? Colors.grey.shade500
                                    : (usingLive
                                        ? const Color(0xFF065F46)
                                        : const Color(0xFF475569)),
                              ),
                            ),
                            Text(
                              ageText,
                              key: Key('leg_eta_trust_${tLeg.routeCode}'),
                              style: TextStyle(
                                fontSize: 10,
                                color: legStale
                                    ? Colors.grey.shade500
                                    : const Color(0xFF64748B),
                              ),
                            ),
                          ],
                        ),
                      );
                    }(),
                    Text(
                      estArrivalText,
                      key: Key('leg_est_arrival_${tLeg.routeCode}'),
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: HopHkTheme.primaryInk,
                      ),
                    ),
                    Text(
                      '$fareLabel$adultRef$bbiLabel',
                      style: const TextStyle(fontSize: 11, color: Color(0xFF334155)),
                    ),
                  ],
                ),
                if (eval != null && eval.isTight) ...[
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 3,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Container(
                        key: const Key('leg_tight_badge'),
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFFEDD5),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: const Color(0xFFFDBA74)),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.directions_run, size: 13, color: Color(0xFF9A3412)),
                            SizedBox(width: 3),
                            Text(
                              'Tight · 時間緊迫',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFF9A3412),
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (eval.nextComfortableEntry != null)
                        Text(
                          'Next: ${eval.nextComfortableEntry!.formattedCountdown}',
                          style: const TextStyle(fontSize: 11, color: Color(0xFF475569)),
                        ),
                    ],
                  ),
                ],
                if (eval != null && eval.fellBackToStatic)
                  const Padding(
                    padding: EdgeInsets.only(top: 4),
                    child: Text(
                      'Live ETAs earlier than arrival; using scheduled headway',
                      key: Key('leg_fallback_headway'),
                      style: TextStyle(fontSize: 11, color: Color(0xFF92400E)),
                    ),
                  ),
                if (eval != null && eval.isStaleData)
                  const Padding(
                    padding: EdgeInsets.only(top: 3),
                    child: Text(
                      'Stale ETA (unfiltered)',
                      key: Key('leg_stale_eta_note'),
                      style: TextStyle(fontSize: 11, color: Color(0xFF9A3412)),
                    ),
                  ),
                if (tLeg.concessionExcluded ||
                    tLeg.cautionBadges.isNotEmpty ||
                    tLeg.disruptionWarnings.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 4,
                    runSpacing: 3,
                    children: [
                      if (tLeg.concessionExcluded)
                        const _MiniTag(
                          label: 'Full fare (excluded)',
                          bg: Color(0xFFFEF3C7),
                          fg: Color(0xFF92400E),
                        ),
                      for (final w in tLeg.disruptionWarnings)
                        _MiniTag(label: w, bg: const Color(0xFFFEE2E2), fg: const Color(0xFF991B1B)),
                      for (final b in tLeg.cautionBadges)
                        _MiniTag(label: b, bg: const Color(0xFFFFEDD5), fg: const Color(0xFF9A3412)),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ServiceStatusDot extends StatelessWidget {
  const _ServiceStatusDot({required this.status});

  final ServiceDotStatus status;

  @override
  Widget build(BuildContext context) {
    final (color, label) = switch (status) {
      ServiceDotStatus.inService => (const Color(0xFF15803D), 'In service'),
      ServiceDotStatus.nearLastService => (const Color(0xFFD97706), 'Near last'),
      ServiceDotStatus.ended => (const Color(0xFF64748B), 'Ended'),
      ServiceDotStatus.disrupted => (const Color(0xFFB91C1C), 'Disrupted'),
    };
    return Tooltip(
      message: label,
      child: Semantics(
        label: 'Service status: $label',
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 9,
              height: 9,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniTag extends StatelessWidget {
  const _MiniTag({required this.label, required this.bg, required this.fg});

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
        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: fg),
      ),
    );
  }
}

class _DisruptionSummaryBanner extends StatelessWidget {
  const _DisruptionSummaryBanner({
    required this.incidents,
    required this.attributionText,
  });

  final List<TrafficIncident> incidents;
  final String attributionText;

  @override
  Widget build(BuildContext context) {
    final hasSuspended = incidents.any(
      (i) => i.isMapped && i.severity == DisruptionSeverity.suspended,
    );
    final mappedCount = incidents.where((i) => i.isMapped).length;
    final infoCount = incidents.length - mappedCount;
    final bg = hasSuspended ? const Color(0xFFFEF2F2) : const Color(0xFFFFF7ED);
    final border = hasSuspended ? const Color(0xFFFCA5A5) : const Color(0xFFFDBA74);
    final fg = hasSuspended ? const Color(0xFF991B1B) : const Color(0xFF9A3412);

    return Card(
      key: const Key('planner_disruption_banner'),
      color: bg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: border),
      ),
      child: ExpansionTile(
        tilePadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
        childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
        leading: Icon(
          hasSuspended ? Icons.report_outlined : Icons.warning_amber_rounded,
          color: fg,
          size: 20,
        ),
        title: Text(
          'Active Traffic / Rail Notices (${incidents.length})',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: fg,
          ),
        ),
        subtitle: Text(
          '$mappedCount affecting routing · $infoCount info only',
          style: TextStyle(fontSize: 11, color: fg.withValues(alpha: 0.9)),
        ),
        children: [
          for (final inc in incidents) ...[
            const Divider(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          _MiniTag(
                            label: inc.mappingLabel,
                            bg: inc.isMapped
                                ? (inc.severity == DisruptionSeverity.suspended
                                    ? const Color(0xFFFEE2E2)
                                    : const Color(0xFFFFEDD5))
                                : const Color(0xFFE2E8F0),
                            fg: inc.isMapped ? fg : const Color(0xFF334155),
                          ),
                          if (inc.isMapped)
                            _MiniTag(
                              label: inc.severity == DisruptionSeverity.suspended
                                  ? 'Suspended'
                                  : 'Delayed',
                              bg: inc.severity == DisruptionSeverity.suspended
                                  ? const Color(0xFFFEE2E2)
                                  : const Color(0xFFFFEDD5),
                              fg: fg,
                            ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        inc.displayTitle,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: HopHkTheme.primaryInk,
                        ),
                      ),
                      if (inc.displaySummary.isNotEmpty &&
                          inc.displaySummary != inc.displayTitle)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            inc.displaySummary,
                            style: const TextStyle(
                              fontSize: 11,
                              color: Color(0xFF475569),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              attributionText,
              key: const Key('planner_disruption_attribution'),
              style: const TextStyle(fontSize: 10, color: Color(0xFF64748B)),
            ),
          ),
        ],
      ),
    );
  }
}
