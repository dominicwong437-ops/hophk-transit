import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

import '../data/app_preferences.dart';
import '../data/models.dart';
import '../data/transit_repository.dart';
import '../eta/eta_coordinator.dart';
import '../eta/eta_models.dart';
import '../eta/tram_ferry_mappings.dart';
import '../map/route_shape.dart';
import 'stop_eta_screen.dart';
import 'widgets/eta_status_chip.dart';
import 'widgets/operator_badge.dart';
import 'widgets/route_shape_map_card.dart';

/// Displays route overview, direction toggle (Outbound/Inbound), fare info,
/// and ordered stop list tapping through to [StopEtaScreen].
class RouteDetailScreen extends StatefulWidget {
  const RouteDetailScreen({
    super.key,
    required this.initialRouteUid,
    required this.repository,
    required this.etaCoordinator,
  });

  final String initialRouteUid;
  final TransitRepository repository;
  final EtaCoordinator etaCoordinator;

  @override
  State<RouteDetailScreen> createState() => _RouteDetailScreenState();
}

class _RouteDetailScreenState extends State<RouteDetailScreen> {
  late String _currentRouteUid;
  RouteDetail? _detail;
  RouteShape? _routeShape;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _currentRouteUid = widget.initialRouteUid;
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final detail = await widget.repository.getRouteDetail(_currentRouteUid);
      RouteShape? resolvedShape;
      if (detail != null) {
        final loadedShape = await widget.repository.loadRouteShape(_currentRouteUid);
        final stopPoints = detail.stops
            .map((e) => LatLng(e.stop.lat, e.stop.lon))
            .toList(growable: false);
        resolvedShape = resolveRouteShapeOrFallback(
          loaded: loadedShape,
          routeUid: _currentRouteUid,
          stopPoints: stopPoints,
        );
      }
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _routeShape = resolvedShape;
        _loading = false;
        if (detail == null) {
          _error = 'Route not found in local database';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Failed to load route: $e';
        _loading = false;
      });
    }
  }

  void _switchDirection(String routeUid) {
    if (routeUid == _currentRouteUid) return;
    _currentRouteUid = routeUid;
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final detail = _detail;
    final prefs = AppPreferencesScope.maybeOf(context);
    final route = detail?.route;
    final isFav = route != null && (prefs?.isFavouriteRoute(route.routeUid) ?? false);
    return Scaffold(
      appBar: AppBar(
        title: Text(
          route != null
              ? '${route.operatorCode} ${route.routeCode}'
              : 'Route Details',
        ),
        actions: [
          if (prefs != null && route != null)
            IconButton(
              key: const Key('route_detail_fav_button'),
              tooltip: isFav ? 'Remove favourite route' : 'Favourite this route',
              onPressed: () => prefs.toggleFavouriteRoute(
                FavouriteRoute(
                  routeUid: route.routeUid,
                  operatorCode: route.operatorCode,
                  routeCode: route.routeCode,
                  destEn: route.destEn,
                  destZh: route.destZh,
                ),
              ),
              icon: Icon(isFav ? Icons.star : Icons.star_border),
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null || detail == null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(_error ?? 'Route unavailable'),
              ),
            )
          : Column(
              children: [
                _buildHeader(detail),
                if (detail.siblingDirections.length > 1)
                  _buildDirectionBar(detail),
                if (_routeShape != null)
                  RouteShapeMapCard(shape: _routeShape!),
                Expanded(
                  child: ListView.separated(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                    itemCount: detail.stops.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (context, index) {
                      final entry = detail.stops[index];
                      return _buildStopTile(detail, entry);
                    },
                  ),
                ),
              ],
            ),
    );
  }

  Widget _buildHeader(RouteDetail detail) {
    final route = detail.route;
    final fareRange = detail.formattedFareRange;
    return Container(
      width: double.infinity,
      color: Colors.white,
      padding: const EdgeInsets.all(16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          OperatorRouteBadge(
            operatorCode: route.operatorCode,
            routeCode: route.routeCode,
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${route.origEn} → ${route.destEn}',
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (route.origZh.isNotEmpty || route.destZh.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    '${route.origZh} → ${route.destZh}',
                    style: TextStyle(fontSize: 13, color: Colors.grey.shade700),
                  ),
                ],
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    EtaStatusChip(
                      status: route.supportsLiveEta
                          ? EtaStatus.live
                          : EtaStatus.staticOnly,
                      labelOverride: route.supportsLiveEta
                          ? 'Live ETA'
                          : 'Static Only',
                    ),
                    if (route.isJointOp)
                      const Chip(
                        label: Text('Joint-Op', style: TextStyle(fontSize: 11)),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    if (fareRange != null)
                      Chip(
                        label: Text(
                          'Fare $fareRange',
                          style: const TextStyle(fontSize: 11),
                        ),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    Chip(
                      label: Text(
                        '${detail.stops.length} stops',
                        style: const TextStyle(fontSize: 11),
                      ),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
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

  Widget _buildDirectionBar(RouteDetail detail) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: const BoxDecoration(
        color: Color(0xFFF8FAFC),
        border: Border(
          top: BorderSide(color: Color(0xFFE2E8F0)),
          bottom: BorderSide(color: Color(0xFFE2E8F0)),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: detail.siblingDirections.map((sib) {
            final selected = sib.routeUid == detail.route.routeUid;
            return Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                selected: selected,
                label: Text(
                  '${sib.boundLabel}: To ${sib.destEn.isNotEmpty ? sib.destEn : sib.destZh}',
                  style: const TextStyle(fontSize: 12),
                ),
                onSelected: (_) => _switchDirection(sib.routeUid),
              ),
            );
          }).toList(),
        ),
      ),
    );
  }

  Widget _buildStopTile(RouteDetail detail, RouteStopEntry entry) {
    final stop = entry.stop;
    final op = detail.route.operatorCode;
    final hasLiveEta = op == 'TRAM'
        ? isTramEtaSupported(stop.stopCode)
        : op == 'FERRY'
            ? isFerryEtaSupported(
                detail.route.routeCode,
                detail.route.bound,
                stopCode: stop.stopCode,
              )
            : (entry.hasEta && detail.route.supportsLiveEta);
    return Card(
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
        leading: CircleAvatar(
          radius: 15,
          backgroundColor: const Color(0xFF0F2D46),
          child: Text(
            '${entry.seq}',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        title: Text(
          stop.nameEn.isNotEmpty ? stop.nameEn : stop.nameZh,
          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
        ),
        subtitle: Text(
          stop.nameZh.isNotEmpty && stop.nameZh != stop.nameEn
              ? '${stop.nameZh} · ${stop.stopCode}'
              : stop.stopCode,
          style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            EtaStatusChip(
              status: hasLiveEta ? EtaStatus.live : EtaStatus.staticOnly,
              labelOverride: hasLiveEta ? 'ETA' : 'Static',
            ),
            const SizedBox(width: 4),
            const Icon(Icons.chevron_right, size: 18),
          ],
        ),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => StopEtaScreen(
                route: detail.route,
                stopEntry: entry,
                etaCoordinator: widget.etaCoordinator,
                firstLast: detail.firstLast,
              ),
            ),
          );
        },
      ),
    );
  }
}
