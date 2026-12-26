import 'dart:async';
import 'dart:isolate';

import 'package:material_ui/material_ui.dart';

import '../data/database_manager.dart';
import '../data/models.dart';
import '../data/transit_repository.dart';
import '../eta/eta_coordinator.dart';
import '../eta/eta_models.dart';
import '../routing/routing.dart';
import '../routing/sqlite_routing_loader.dart';
import 'theme.dart';
import 'widgets/eta_status_chip.dart';
import 'widgets/operator_badge.dart';

/// Top-level isolate entry point so planning never blocks the UI thread on live DBs.
RoutingResult _runPlanInIsolate(
  (RoutingGraph, RoutingQuery) args,
) {
  final (graph, query) = args;
  return JourneyRouter(graph).plan(query);
}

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
    this.externalOrigin,
    this.externalDestination,
    this.externalEndpointSeq = 0,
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

  /// Optional external stop override from the Nearby/Map tab.
  /// Increment [externalEndpointSeq] whenever a new stop is pushed.
  final TransitStop? externalOrigin;
  final TransitStop? externalDestination;
  final int externalEndpointSeq;

  @override
  State<JourneyPlannerScreen> createState() => _JourneyPlannerScreenState();
}

class _JourneyPlannerScreenState extends State<JourneyPlannerScreen> {
  TransitStop? _origin;
  TransitStop? _destination;
  late DateTime _departureTime;
  bool _isPublicHoliday = false;
  double _walkSpeedMps = 1.2;
  bool _badWeather = false;

  RoutingGraph? _cachedGraph;
  String? _cachedVersion;
  bool _planning = false;
  String? _error;
  RoutingResult? _result;

  final Map<String, EtaResult> _legEtas = {};
  bool _enrichingEta = false;
  int _planGen = 0;

  @override
  void initState() {
    super.initState();
    _origin = widget.externalOrigin ?? widget.initialOrigin;
    _destination = widget.externalDestination ?? widget.initialDestination;
    _departureTime = widget.initialDepartureTime ?? DateTime.now();
    _cachedGraph = widget.initialGraph;
    _result = widget.initialResult;
    if (_result != null && widget.enableEtaEnrichment) {
      final gen = _planGen;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && gen == _planGen) {
          _enrichTopItineraries(_result!.itineraries, gen);
        }
      });
    }
  }

  @override
  void didUpdateWidget(covariant JourneyPlannerScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.externalEndpointSeq != oldWidget.externalEndpointSeq) {
      setState(() {
        if (widget.externalOrigin != null) {
          _origin = widget.externalOrigin;
        }
        if (widget.externalDestination != null) {
          _destination = widget.externalDestination;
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
    _cachedGraph = loaded;
    _cachedVersion = version;
    return loaded;
  }

  VenueAnchor _toAnchor(TransitStop stop, String role) {
    return VenueAnchor.centroid(
      id: '$role:${stop.stopUid}',
      nameEn: stop.nameEn.isNotEmpty ? stop.nameEn : stop.stopUid,
      nameZh: stop.nameZh.isNotEmpty ? stop.nameZh : null,
      lat: stop.lat,
      lon: stop.lon,
    );
  }

  void _swapEndpoints() {
    setState(() {
      final tmp = _origin;
      _origin = _destination;
      _destination = tmp;
    });
  }

  Future<void> _pickStop({required bool isOrigin}) async {
    final picked = await showModalBottomSheet<TransitStop>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _StopPickerSheet(
        repository: widget.repository,
        title: isOrigin ? 'Select Origin Stop' : 'Select Destination Stop',
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      if (isOrigin) {
        _origin = picked;
      } else {
        _destination = picked;
      }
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
    final orig = _origin;
    final dest = _destination;
    if (orig == null || dest == null) {
      setState(() => _error = 'Please pick both an origin and destination stop.');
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
      final graph = await _getGraph();
      if (!mounted || gen != _planGen) return;
      final query = RoutingQuery(
        origin: _toAnchor(orig, 'orig'),
        destination: _toAnchor(dest, 'dest'),
        departureTime: _departureTime,
        isPublicHoliday: _isPublicHoliday,
        disruptionOverlay: widget.disruptionOverlay,
        config: RoutingConfig(
          walkSpeedMps: _walkSpeedMps,
          badWeather: _badWeather,
        ),
      );

      // Run in a background isolate on large live-scale graphs to keep UI jank-free.
      final RoutingResult res;
      if (graph.stops.length > 200) {
        res = await Isolate.run(() => _runPlanInIsolate((graph, query)));
      } else {
        res = JourneyRouter(graph).plan(query);
      }

      if (!mounted || gen != _planGen) return;
      setState(() {
        _result = res;
        _planning = false;
      });

      // Live ETA enrichment runs asynchronously after offline results render (never blocks!).
      if (widget.enableEtaEnrichment && res.itineraries.isNotEmpty) {
        _enrichTopItineraries(res.itineraries, gen);
      }
    } catch (e) {
      if (!mounted || gen != _planGen) return;
      setState(() {
        _planning = false;
        _error = 'Journey planning failed: $e';
      });
    }
  }

  String _etaKey(TransitLeg leg) => '${leg.routeUid}@${leg.fromStopUid}';

  Future<void> _enrichTopItineraries(
    List<JourneyItinerary> itineraries,
    int gen,
  ) async {
    final graph = _cachedGraph;
    final queryByKey = <String, EtaQuery>{};
    for (final it in itineraries) {
      for (final leg in it.transitLegs) {
        final key = _etaKey(leg);
        if (queryByKey.containsKey(key)) continue;
        final stop = graph?.stops[leg.fromStopUid];
        final route = graph?.routes[leg.routeUid];
        final supportsEta = leg.operatorCode != 'TRAM' &&
            leg.operatorCode != 'FERRY' &&
            leg.operatorCode != 'LRTFeeder';
        queryByKey[key] = EtaQuery(
          operatorCode: leg.operatorCode,
          routeCode: leg.routeCode,
          bound: leg.bound,
          stopCode: stop?.stopCode ?? leg.fromStopUid.split(':').last,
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
      setState(() {
        for (var i = 0; i < keys.length; i++) {
          _legEtas[keys[i]] = results[i];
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

  @override
  Widget build(BuildContext context) {
    final result = _result;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Journey Planner'),
        actions: [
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
        padding: const EdgeInsets.all(14),
        children: [
          _buildInputCard(),
          const SizedBox(height: 12),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text(
                _error!,
                style: const TextStyle(color: Color(0xFF991B1B), fontWeight: FontWeight.w600),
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
              Text(
                'Top Options (${result.itineraries.length}) · Estimated · ${(result.stats.elapsedMicros / 1000).toStringAsFixed(1)} ms',
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF475569),
                ),
              ),
              const SizedBox(height: 8),
              for (var i = 0; i < result.itineraries.length; i++) ...[
                _ItineraryCard(
                  index: i + 1,
                  itinerary: result.itineraries[i],
                  legEtas: _legEtas,
                  etaKeyFor: _etaKey,
                  initiallyExpanded: i == 0,
                ),
                const SizedBox(height: 10),
              ],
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
                        isFallback: true,
                      ),
                      if (i + 1 < result.fallbackItineraries.length)
                        const SizedBox(height: 8),
                    ],
                  ],
                ),
              ),
          ],
        ],
      ),
    );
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
                        label: 'Origin',
                        value: _stopDisplay(_origin, 'Choose origin stop...'),
                        selected: _origin != null,
                        onTap: () => _pickStop(isOrigin: true),
                      ),
                      const SizedBox(height: 8),
                      _StopField(
                        key: const Key('planner_dest_field'),
                        icon: Icons.place,
                        iconColor: const Color(0xFFC62828),
                        label: 'Destination',
                        value: _stopDisplay(_destination, 'Choose destination stop...'),
                        selected: _destination != null,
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
                FilterChip(
                  key: const Key('planner_weather_chip'),
                  avatar: const Icon(Icons.umbrella_outlined, size: 16),
                  label: const Text('Bad weather'),
                  selected: _badWeather,
                  onSelected: (v) => setState(() => _badWeather = v),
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
                      value: _walkSpeedMps,
                      isDense: true,
                      items: const [
                        DropdownMenuItem(value: 1.0, child: Text('Walk 1.0 m/s')),
                        DropdownMenuItem(value: 1.2, child: Text('Walk 1.2 m/s')),
                        DropdownMenuItem(value: 1.5, child: Text('Walk 1.5 m/s')),
                      ],
                      onChanged: (v) {
                        if (v != null) setState(() => _walkSpeedMps = v);
                      },
                    ),
                  ),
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
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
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
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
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
    this.initiallyExpanded = false,
    this.isFallback = false,
  });

  final int index;
  final JourneyItinerary itinerary;
  final Map<String, EtaResult> legEtas;
  final String Function(TransitLeg) etaKeyFor;
  final bool initiallyExpanded;
  final bool isFallback;

  @override
  Widget build(BuildContext context) {
    final fareText = itinerary.fareStatus == FareStatus.unknown || itinerary.totalFareCents == null
        ? 'Unknown fare'
        : itinerary.formattedFareLabel;
    final walkM = itinerary.totalWalkMeters.round();
    final xferLabel = itinerary.transfers == 0
        ? 'Direct'
        : '${itinerary.transfers} transfer${itinerary.transfers == 1 ? '' : 's'}';

    final statusTags = <String>[
      if (itinerary.isDisruptionDemoted) 'Service Suspended',
      if (itinerary.isHigherFareFallback) 'Higher-fare fallback',
      if (itinerary.isShortWalkDominated) 'Walk may be faster',
      if (itinerary.isWalkRadiusFallback) 'Extended walk',
    ];

    return Card(
      color: isFallback ? const Color(0xFFF8FAFC) : Colors.white,
      child: ExpansionTile(
        initiallyExpanded: initiallyExpanded,
        tilePadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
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
            const _MiniTag(label: 'Estimated', bg: Color(0xFFE0F2FE), fg: Color(0xFF0369A1)),
            _MiniTag(
              label: fareText,
              bg: itinerary.totalFareCents == null ? const Color(0xFFFEF3C7) : const Color(0xFFECFDF5),
              fg: itinerary.totalFareCents == null ? const Color(0xFF92400E) : const Color(0xFF065F46),
            ),
          ],
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '$xferLabel · Walk ${walkM}m',
                style: const TextStyle(fontSize: 12, color: Color(0xFF475569)),
              ),
              if (statusTags.isNotEmpty ||
                  itinerary.cautionBadges.isNotEmpty ||
                  itinerary.disruptionWarnings.isNotEmpty) ...[
                const SizedBox(height: 5),
                Wrap(
                  spacing: 5,
                  runSpacing: 4,
                  children: [
                    for (final w in itinerary.disruptionWarnings)
                      _MiniTag(label: w, bg: const Color(0xFFFEE2E2), fg: const Color(0xFF991B1B)),
                    for (final t in statusTags)
                      _MiniTag(label: t, bg: const Color(0xFFFEE2E2), fg: const Color(0xFF991B1B)),
                    for (final b in itinerary.cautionBadges)
                      _MiniTag(label: b, bg: const Color(0xFFFFEDD5), fg: const Color(0xFF9A3412)),
                  ],
                ),
              ],
            ],
          ),
        ),
        children: [
          const Divider(height: 12),
          for (final leg in itinerary.legs) _buildLegRow(leg),
        ],
      ),
    );
  }

  Widget _buildLegRow(JourneyLeg leg) {
    if (leg is WalkLeg) {
      final tags = <String>[
        leg.distanceSource == WalkDistanceSource.verified ? 'verified' : 'est.',
        if (leg.isMtrInterchange) 'MTR interchange',
        if (leg.isSameStopGroup) 'same stop group',
        if (leg.hardSlope) 'steep slope',
        if (leg.badWeatherApplied) 'bad weather',
        if (leg.isCentroidFallback) 'centroid',
      ];
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              leg.isMtrInterchange ? Icons.transfer_within_a_station : Icons.directions_walk,
              size: 18,
              color: const Color(0xFF64748B),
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
                  Text(
                    '${leg.distanceMeters.round()}m · ${_fmtDuration(leg.durationSec)} (${tags.join(', ')})',
                    style: const TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    final tLeg = leg as TransitLeg;
    final eta = legEtas[etaKeyFor(tLeg)];
    final fareLabel = tLeg.fareKnown && tLeg.fareCents != null
        ? 'HK\$${(tLeg.fareCents! / 100).toStringAsFixed(1)}'
        : 'Unknown fare';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          OperatorRouteBadge(
            operatorCode: tLeg.operatorCode,
            routeCode: tLeg.routeCode,
            compact: true,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${tLeg.fromStopName} → ${tLeg.toStopName}',
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                ),
                Text(
                  'Wait ~${(tLeg.waitSec / 60).ceil()}m · Ride ~${(tLeg.inVehicleSec / 60).ceil()}m · $fareLabel'
                  '${tLeg.bbiAppliedCents > 0 ? ' (BBI -HK\$${(tLeg.bbiAppliedCents / 100).toStringAsFixed(1)})' : ''}',
                  style: const TextStyle(fontSize: 11, color: Color(0xFF475569)),
                ),
                if (eta != null) ...[
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      EtaStatusChip(status: eta.status),
                      if (eta.entries.isNotEmpty)
                        Text(
                          eta.entries.take(2).map((e) => e.formattedCountdown).join(', '),
                          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
                        ),
                    ],
                  ),
                ],
                if (tLeg.cautionBadges.isNotEmpty || tLeg.disruptionWarnings.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 4,
                    runSpacing: 3,
                    children: [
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

class _StopPickerSheet extends StatefulWidget {
  const _StopPickerSheet({
    required this.repository,
    required this.title,
  });

  final TransitRepository repository;
  final String title;

  @override
  State<_StopPickerSheet> createState() => _StopPickerSheetState();
}

class _StopPickerSheetState extends State<_StopPickerSheet> {
  final TextEditingController _controller = TextEditingController();
  Timer? _debounce;
  int _searchSeq = 0;
  List<TransitStop> _stops = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _runSearch('');
  }

  void _onSearchChanged(String q) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 150), () {
      _runSearch(q);
    });
  }

  Future<void> _runSearch(String q) async {
    final seq = ++_searchSeq;
    setState(() => _loading = true);
    final rows = await widget.repository.searchStops(query: q, limit: 40);
    if (!mounted || seq != _searchSeq) return;
    setState(() {
      _stops = rows;
      _loading = false;
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SizedBox(
        height: 460,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.title,
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                key: const Key('stop_picker_search_field'),
                controller: _controller,
                autofocus: true,
                decoration: const InputDecoration(
                  hintText: 'Search stop (EN or 2-char 中文 e.g. 中環)',
                  prefixIcon: Icon(Icons.search),
                ),
                onChanged: _onSearchChanged,
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _stops.isEmpty
                  ? const Center(child: Text('No matching stops found.'))
                  : ListView.separated(
                      itemCount: _stops.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (ctx, i) {
                        final s = _stops[i];
                        return ListTile(
                          dense: true,
                          title: Text(
                            s.nameEn.isNotEmpty ? s.nameEn : s.stopUid,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${s.nameZh.isNotEmpty ? '${s.nameZh} · ' : ''}${s.operatorCode} · ${s.stopCode}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () => Navigator.of(ctx).pop(s),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
