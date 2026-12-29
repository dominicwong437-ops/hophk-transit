import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

import '../data/app_preferences.dart';
import '../data/models.dart';
import '../data/transit_repository.dart';
import '../eta/eta_coordinator.dart';
import '../eta/tram_ferry_mappings.dart';
import '../map/location_provider.dart';
import '../map/offline_map_manager.dart';
import '../map/offline_ped_graph_manager.dart';
import '../map/route_shape.dart';
import 'route_service_status.dart';
import 'stop_eta_screen.dart';
import 'theme/hophk_theme.dart';
import 'timeline_formatters.dart';
import 'widgets/bbi_query_sheet.dart';
import 'widgets/operator_badge.dart';
import 'widgets/route_shape_map_card.dart';
import 'widgets/ui_state_views.dart';

/// Page 3: Route Detail (UI-ALL-1).
///
/// Locked rules by Doll:
/// - Top row: back chevron, official operator/MTR line pill + `往 XX`,
///   favourite star ONLY (NO share button).
/// - Second line: `ServiceStatusIndicator` + dynamic `營運日` copy computed
///   from SQLite `first_last` + `frequency` (zero forbidden status words).
/// - Slim blue `全程車費 $X.X` bar + `往返切換` + neutral `轉乘優惠 ›` entry pill
///   directly under `RouteShapeMapCard` (NO count when unverified/empty).
/// - Section-fare ONE-marker rule: inline amber `分段收費起點 · $X.X` divider bar
///   between fare sections alongside per-stop fare column (no row pill).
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
    this.offlinePedGraphManager,
    this.locationProvider,
    this.onSetPlannerOrigin,
    this.onSetPlannerDestination,
    this.bbiEntries = const [],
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
  final OfflinePedGraphManager? offlinePedGraphManager;
  final LocationProvider? locationProvider;
  final ValueChanged<TransitStop>? onSetPlannerOrigin;
  final ValueChanged<TransitStop>? onSetPlannerDestination;

  /// Verified BBI entries passed to [BbiQuerySheet]. Empty in production when
  /// live `bbi_rule == 0`; test/preview callers may inject fixture entries.
  final List<BbiQueryEntry> bbiEntries;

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
    final colors = HopHkColors.of(context);
    final detail = _detail;
    final prefs = AppPreferencesScope.maybeOf(context);
    final route = detail?.route;
    final isFav =
        route != null && (prefs?.isFavouriteRoute(route.routeUid) ?? false);
    final destText = route == null
        ? '路線詳情'
        : '往 ${stripConcessionParenthetical(route.destZh.isNotEmpty ? route.destZh : route.destEn)}';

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
                  Expanded(
                    child: Text(
                      destText,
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
    final hasAnySectionFares = detail.sectionFares.isNotEmpty;

    final listItems = <Widget>[];
    for (final entry in detail.stops) {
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
        ),
      );
    }

    final destText = stripConcessionParenthetical(
      route.destZh.isNotEmpty ? route.destZh : route.destEn,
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
        Container(
          color: colors.cardSurface,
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
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: colors.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (detail.siblingDirections.length > 1)
          _buildDirectionBar(detail, colors),
        if (_routeShape != null)
          RouteShapeMapCard(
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
            fullscreenTitle:
                '${stripGmbRegionPrefix(route.operatorCode, route.routeCode)} · 往 $destText',
          ),
        // Below map: slim blue 全程車費 bar + 往返切換 + neutral 轉乘優惠 › pill.
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (fullFareCents != null)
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
                        '\$${(fullFareCents / 100).toStringAsFixed(1)}',
                        style: TextStyle(
                          fontSize: 15,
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
                  if (nextSibling != null) ...[
                    Expanded(
                      child: OutlinedButton.icon(
                        key: const Key('route_detail_reverse_btn'),
                        onPressed: () =>
                            _switchDirection(nextSibling.routeUid),
                        icon: Icon(
                          Icons.swap_horiz_rounded,
                          size: 16,
                          color: colors.textPrimary,
                        ),
                        label: Text(
                          '往返切換',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: colors.textPrimary,
                          ),
                        ),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: colors.textPrimary,
                          side: BorderSide(color: colors.cardBorder),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius:
                                BorderRadius.circular(HopHkTheme.radiusChip),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: OutlinedButton(
                      key: const Key('route_detail_bbi_entry_btn'),
                      onPressed: () => BbiQuerySheet.show(
                        context,
                        routeCode: route.routeCode,
                        operatorCode: route.operatorCode,
                        entries: widget.bbiEntries,
                        offlineMapManager: widget.offlineMapManager,
                        offlinePedGraphManager: widget.offlinePedGraphManager,
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: colors.textPrimary,
                        side: BorderSide(color: colors.cardBorder),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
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
                            size: 15,
                            color: colors.textSecondary,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            widget.bbiEntries.isNotEmpty
                                ? '轉乘優惠 · ${widget.bbiEntries.length}'
                                : '轉乘優惠',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              color: colors.textPrimary,
                            ),
                          ),
                          const SizedBox(width: 2),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 16,
                            color: colors.textMuted,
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
          child: Column(
            children: listItems,
          ),
        ),
      ],
    );
  }

  Widget _buildDirectionBar(RouteDetail detail, HopHkColors colors) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: colors.surfaceBg,
        border: Border(
          top: BorderSide(color: colors.cardBorder),
          bottom: BorderSide(color: colors.cardBorder),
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
                showCheckmark: false,
                selectedColor: colors.selectedBg,
                backgroundColor: Colors.transparent,
                side: BorderSide(
                  color: selected ? colors.selectedBg : colors.cardBorder,
                ),
                label: Text(
                  '往 $dest',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: selected ? colors.selectedFg : colors.textSecondary,
                  ),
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
    HopHkColors colors, {
    int? stopFareCents,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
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
        ? (isDark ? const Color(0xFF0A2E1A) : const Color(0xFFE6F4EA))
        : isAlighting
            ? (isDark ? const Color(0xFF28133D) : const Color(0xFFF3E8FF))
            : isSelected
                ? (isDark ? const Color(0xFF0D2B2A) : const Color(0xFFF0FDFA))
                : colors.cardSurface;
    final Color borderColor = isSelected
        ? colors.accentTeal
        : isBoarding
            ? const Color(0xFF15803D)
            : isAlighting
                ? const Color(0xFF7E22CE)
                : colors.cardBorder;
    final Color badgeColor = isBoarding
        ? const Color(0xFF15803D)
        : isAlighting
            ? const Color(0xFF7E22CE)
            : isSelected
                ? colors.accentTeal
                : accentColor;
    final Color badgeFg = badgeColor.computeLuminance() > 0.5
        ? const Color(0xFF0F172A)
        : Colors.white;

    final etaColors = HopHkTheme.etaChipColorsOf(
      context,
      hasLiveEta ? EtaTrustStyle.live : EtaTrustStyle.offline,
    );

    final title = stripConcessionParenthetical(
      stop.nameZh.isNotEmpty ? stop.nameZh : stop.nameEn,
    );
    final subtitle = stop.nameEn.isNotEmpty && stop.nameEn != stop.nameZh
        ? stripConcessionParenthetical(stop.nameEn)
        : '';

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
                        style: TextStyle(
                          color: badgeFg,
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
                                  style: TextStyle(
                                    fontWeight: FontWeight.w700,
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
                            const SizedBox(height: 2),
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: colors.textSecondary,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (stopFareCents != null) ...[
                      const SizedBox(width: 6),
                      Text(
                        '\$${(stopFareCents / 100).toStringAsFixed(1)}',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: colors.textSecondary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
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
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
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
                                    hasLiveEta
                                        ? Icons.sensors
                                        : Icons.schedule_rounded,
                                    size: 12,
                                    color: etaColors.foreground,
                                  ),
                                  const SizedBox(width: 3),
                                  Text(
                                    hasLiveEta ? '即時' : '班次',
                                    style: TextStyle(
                                      color: etaColors.foreground,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 2),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 18,
                              color: colors.textMuted,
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
