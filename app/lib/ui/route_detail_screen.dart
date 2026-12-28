import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

import '../data/app_preferences.dart';
import '../data/models.dart';
import '../data/transit_repository.dart';
import '../eta/eta_coordinator.dart';
import '../eta/eta_models.dart';
import '../eta/tram_ferry_mappings.dart';
import '../map/location_provider.dart';
import '../map/offline_map_manager.dart';
import '../map/route_shape.dart';
import 'route_service_status.dart';
import 'stop_eta_screen.dart';
import 'theme/hophk_theme.dart';
import 'widgets/eta_status_chip.dart';
import 'widgets/operator_badge.dart';
import 'widgets/route_shape_map_card.dart';

/// Page 3: Route Detail (UI Stage 2).
///
/// Locked rules by Doll:
/// - Top row: back chevron, official operator/MTR line pill + `往 XX`,
///   favourite star ONLY (NO share button).
/// - Second line: `ServiceStatusIndicator` + dynamic `營運日` copy computed
///   from SQLite `first_last` + `frequency` (zero forbidden status words).
/// - Slim `全程車費` bar directly under `RouteShapeMapCard`.
/// - Inline amber `分段收費起點 · $X.X` divider bar directly between the
///   previous fare segment's last stop and the section-fare first stop.
/// - Boarding (`上車`, green) and alighting (`落車`, purple) stop highlights
///   when entered from Journey Planner (`planRoute`).
class RouteDetailScreen extends StatefulWidget {
  const RouteDetailScreen({
    super.key,
    required this.initialRouteUid,
    required this.repository,
    required this.etaCoordinator,
    this.entrySource = RouteDetailEntrySource.searchRoute,
    this.estimatedBoardTime,
    this.boardingStopUid,
    this.alightingStopUid,
    this.disruptionTone,
    this.boardingStopEtaCount,
    this.precedingStopsMaxEtaCount,
    this.nowFn,
    this.initialDetail,
    this.initialRouteShape,
    this.offlineMapManager,
    this.locationProvider,
    this.onSetPlannerOrigin,
    this.onSetPlannerDestination,
  });

  final String initialRouteUid;
  final TransitRepository repository;
  final EtaCoordinator etaCoordinator;
  final RouteDetailEntrySource entrySource;
  final DateTime? estimatedBoardTime;
  final String? boardingStopUid;
  final String? alightingStopUid;
  final ServiceStatusTone? disruptionTone;
  final int? boardingStopEtaCount;
  final int? precedingStopsMaxEtaCount;
  final DateTime Function()? nowFn;
  final RouteDetail? initialDetail;
  final RouteShape? initialRouteShape;
  final OfflineMapManager? offlineMapManager;
  final LocationProvider? locationProvider;
  final ValueChanged<TransitStop>? onSetPlannerOrigin;
  final ValueChanged<TransitStop>? onSetPlannerDestination;

  @override
  State<RouteDetailScreen> createState() => _RouteDetailScreenState();
}

class _RouteDetailScreenState extends State<RouteDetailScreen> {
  late String _currentRouteUid;
  RouteDetail? _detail;
  RouteShape? _routeShape;
  int? _selectedStopSeq;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _currentRouteUid = widget.initialRouteUid;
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
      _loading = false;
    } else {
      _load();
    }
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
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _routeShape = resolvedShape;
        _loading = false;
        if (detail == null) {
          _error = '找不到此路線資料';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '載入路線失敗：$e';
        _loading = false;
      });
    }
  }

  void _switchDirection(String routeUid) {
    if (routeUid == _currentRouteUid) return;
    _currentRouteUid = routeUid;
    _selectedStopSeq = null;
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
    final detail = _detail;
    final prefs = AppPreferencesScope.maybeOf(context);
    final route = detail?.route;
    final isFav =
        route != null && (prefs?.isFavouriteRoute(route.routeUid) ?? false);
    final destText = route == null
        ? '路線詳情'
        : '往 ${route.destZh.isNotEmpty ? route.destZh : route.destEn}';

    return Scaffold(
      appBar: AppBar(
        backgroundColor: HopHkTheme.cardSurface,
        foregroundColor: HopHkTheme.textPrimary,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        titleSpacing: 0,
        title: route == null
            ? const Text('路線詳情')
            : Row(
                children: [
                  OperatorRouteBadge(
                    operatorCode: route.operatorCode,
                    routeCode: route.routeCode,
                    compact: true,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      destText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: HopHkTheme.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
        actions: [
          if (prefs != null && route != null)
            IconButton(
              key: const Key('route_detail_fav_button'),
              tooltip: isFav ? '取消收藏路線' : '收藏此路線',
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
                color: isFav
                    ? const Color(0xFFF59E0B)
                    : HopHkTheme.textSecondary,
              ),
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null || detail == null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(_error ?? '路線資料暫時無法使用'),
                  ),
                )
              : _buildBody(detail),
    );
  }

  Widget _buildBody(RouteDetail detail) {
    final route = detail.route;
    final refTime = widget.entrySource == RouteDetailEntrySource.planRoute &&
            widget.estimatedBoardTime != null
        ? widget.estimatedBoardTime!
        : (widget.nowFn?.call() ?? DateTime.now());
    final status = computeRouteServiceStatus(
      routeUid: route.routeUid,
      entrySource: widget.entrySource,
      referenceTime: refTime,
      firstLastRows: detail.firstLast,
      frequencies: detail.frequencies,
      disruptionTone: widget.disruptionTone,
      etaRouteUid: route.routeUid,
      etaDirection: route.bound,
      routeDirection: route.bound,
      boardingStopEtaCount: widget.boardingStopEtaCount,
      precedingStopsMaxEtaCount: widget.precedingStopsMaxEtaCount,
    );

    final accentColor = _routeAccentColor(route);
    final sectionDividers = computeSectionFareDividers(detail.sectionFares);
    final fullFareCents = detail.maxFareCents ?? detail.minFareCents;

    // Build flattened stop + inline section-fare divider list so dividers sit
    // strictly between previous fare segment's last stop and section-fare start stop.
    final listItems = <Widget>[];
    for (final entry in detail.stops) {
      final dividerFare = sectionDividers[entry.seq];
      if (dividerFare != null) {
        listItems.add(_SectionFareDividerBar(
          key: Key('section_fare_divider_${entry.seq}'),
          fareCents: dividerFare,
        ));
      }
      listItems.add(_buildStopTile(detail, entry, accentColor));
    }

    return ListView(
      padding: const EdgeInsets.only(bottom: 28),
      children: [
        // Second line: 4-state indicator + dynamic service-day interval copy.
        Container(
          color: HopHkTheme.cardSurface,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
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
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: HopHkTheme.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (detail.siblingDirections.length > 1) _buildDirectionBar(detail),
        if (_routeShape != null)
          RouteShapeMapCard(
            shape: _routeShape!,
            lineColor: accentColor,
            offlineMapManager: widget.offlineMapManager,
            stops: detail.stops,
            selectedStopSeq: _selectedStopSeq,
            onStopSelected: (seq) => setState(() => _selectedStopSeq = seq),
            locationProvider: widget.locationProvider,
            gpsEnabled: AppPreferencesScope.maybeOf(context)?.gpsEnabled ?? true,
          ),
        // Slim 全程車費 bar directly under the map card.
        if (fullFareCents != null)
          Container(
            key: const Key('route_detail_full_fare_bar'),
            margin: const EdgeInsets.fromLTRB(16, 6, 16, 8),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: const Color(0xFFF1F5F9),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: HopHkTheme.cardBorder),
            ),
            child: Row(
              children: [
                const Text(
                  '全程車費',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: HopHkTheme.textSecondary,
                  ),
                ),
                const Spacer(),
                Text(
                  '\$${(fullFareCents / 100).toStringAsFixed(1)}',
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    color: HopHkTheme.textPrimary,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
          child: Column(
            children: listItems,
          ),
        ),
      ],
    );
  }

  Widget _buildDirectionBar(RouteDetail detail) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: const BoxDecoration(
        color: Color(0xFFF8FAFC),
        border: Border(
          top: BorderSide(color: HopHkTheme.cardBorder),
          bottom: BorderSide(color: HopHkTheme.cardBorder),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: detail.siblingDirections.map((sib) {
            final selected = sib.routeUid == detail.route.routeUid;
            final dest = sib.destZh.isNotEmpty ? sib.destZh : sib.destEn;
            return Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                selected: selected,
                label: Text(
                  '往 $dest',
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

  Widget _buildStopTile(
    RouteDetail detail,
    RouteStopEntry entry,
    Color accentColor,
  ) {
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

    final isBoarding = widget.boardingStopUid != null &&
        stop.stopUid == widget.boardingStopUid;
    final isAlighting = widget.alightingStopUid != null &&
        stop.stopUid == widget.alightingStopUid;
    final isSelected = _selectedStopSeq == entry.seq;
    final prefs = AppPreferencesScope.maybeOf(context);
    final isFavStop = prefs?.isFavouriteStop(stop.stopUid) ?? false;

    final Color bgColor = isBoarding
        ? const Color(0xFFE6F4EA) // green tint for 上車
        : isAlighting
            ? const Color(0xFFF3E8FF) // purple tint for 落車
            : isSelected
                ? const Color(0xFFF0FDFA) // subtle teal tint when selected
                : HopHkTheme.cardSurface;
    final Color borderColor = isSelected
        ? HopHkTheme.accentTeal
        : isBoarding
            ? const Color(0xFF15803D)
            : isAlighting
                ? const Color(0xFF7E22CE)
                : HopHkTheme.cardBorder;
    final Color badgeColor = isBoarding
        ? const Color(0xFF15803D)
        : isAlighting
            ? const Color(0xFF7E22CE)
            : isSelected
                ? HopHkTheme.accentTeal
                : accentColor;

    final title = stop.nameZh.isNotEmpty ? stop.nameZh : stop.nameEn;
    final subtitle = stop.nameEn.isNotEmpty && stop.nameEn != stop.nameZh
        ? stop.nameEn
        : stop.stopCode;

    void openStopEta() {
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
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        key: Key('route_detail_stop_row_${entry.seq}'),
        color: bgColor,
        borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
        child: InkWell(
          borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
          onTap: () => setState(() => _selectedStopSeq = entry.seq),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
              border: Border.all(
                color: borderColor,
                width: isSelected
                    ? 1.8
                    : (isBoarding || isAlighting)
                        ? 1.5
                        : 1.0,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    CircleAvatar(
                      radius: 14,
                      backgroundColor: badgeColor,
                      child: Text(
                        '${entry.seq}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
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
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w700,
                                    fontSize: 14,
                                    color: HopHkTheme.textPrimary,
                                  ),
                                ),
                              ),
                              if (isBoarding) ...[
                                const SizedBox(width: 6),
                                _StopRoleBadge(
                                  key: const Key('route_detail_boarding_badge'),
                                  label: '上車',
                                  color: const Color(0xFF15803D),
                                ),
                              ],
                              if (isAlighting) ...[
                                const SizedBox(width: 6),
                                _StopRoleBadge(
                                  key:
                                      const Key('route_detail_alighting_badge'),
                                  label: '落車',
                                  color: const Color(0xFF7E22CE),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12,
                              color: HopHkTheme.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    InkWell(
                      key: Key('route_detail_open_eta_${entry.seq}'),
                      borderRadius: BorderRadius.circular(8),
                      onTap: openStopEta,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 2,
                          vertical: 4,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            EtaStatusChip(
                              status:
                                  hasLiveEta ? EtaStatus.live : EtaStatus.staticOnly,
                              labelOverride: hasLiveEta ? 'ETA' : '班次',
                            ),
                            const SizedBox(width: 2),
                            const Icon(
                              Icons.chevron_right_rounded,
                              size: 18,
                              color: HopHkTheme.textSecondary,
                            ),
                          ],
                        ),
                      ),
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
    final fg = active ? const Color(0xFFB45309) : HopHkTheme.accentTeal;
    final bg = active ? const Color(0xFFFEF3C7) : Colors.white;
    final border =
        active ? const Color(0xFFF59E0B) : const Color(0xFF99F6E4);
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
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFFFEF3C7),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFF59E0B), width: 1),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.payments_outlined,
            size: 15,
            color: Color(0xFF92400E),
          ),
          const SizedBox(width: 6),
          Text(
            '分段收費起點 · \$${(fareCents / 100).toStringAsFixed(1)}',
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: Color(0xFF92400E),
              fontFeatures: [FontFeature.tabularFigures()],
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
