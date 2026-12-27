import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../data/app_preferences.dart';
import '../data/models.dart';
import '../eta/eta_coordinator.dart';
import '../eta/eta_models.dart';
import '../eta/eta_trust.dart';
import 'theme.dart';
import 'widgets/eta_status_chip.dart';
import 'widgets/operator_badge.dart';

/// Displays direct Tier-A realtime ETA (or explicit static-only schedule notice)
/// for a single route stop.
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
  });

  final TransitRoute route;
  final RouteStopEntry stopEntry;
  final EtaCoordinator etaCoordinator;
  final List<FirstLastInfo> firstLast;
  final Duration autoRefreshInterval;
  final DateTime Function()? nowFn;
  final int? walkDistanceMeters;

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
        // Keep last good data on transient error so age grows without blanking.
        if (res.status == EtaStatus.error && _result != null && _result!.entries.isNotEmpty) {
          _lastRefreshError = res.message ?? 'Refresh failed — showing last arrivals';
        } else {
          _result = res;
          _lastRefreshError = null;
        }
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        if (_result != null) {
          _lastRefreshError = 'Refresh failed — showing last arrivals';
        }
        _loading = false;
      });
    } finally {
      _inFlight = false;
    }
  }

  String _formatHktClock(DateTime? utcTime) {
    if (utcTime == null) return '--:--';
    final hkt = utcTime.toUtc().add(const Duration(hours: 8));
    final hh = hkt.hour.toString().padLeft(2, '0');
    final mm = hkt.minute.toString().padLeft(2, '0');
    final ss = hkt.second.toString().padLeft(2, '0');
    return '$hh:$mm:$ss HKT';
  }

  @override
  Widget build(BuildContext context) {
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

    final stopDisplayName = stop.nameZh.isNotEmpty ? stop.nameZh : stop.nameEn;
    final titleText = widget.walkDistanceMeters != null
        ? '$stopDisplayName · ${widget.walkDistanceMeters}m'
        : stopDisplayName;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          titleText,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          if (prefs != null)
            IconButton(
              key: const Key('stop_eta_fav_button'),
              tooltip: isFav ? '取消收藏車站' : '收藏此車站',
              onPressed: () => prefs.toggleFavouriteStop(favStop),
              icon: Icon(isFav ? Icons.star : Icons.star_border),
            ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _loadEta,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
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
                            stop.nameEn.isNotEmpty ? stop.nameEn : stop.nameZh,
                            style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (stop.nameZh.isNotEmpty &&
                              stop.nameZh != stop.nameEn) ...[
                            const SizedBox(height: 2),
                            Text(
                              stop.nameZh,
                              style: TextStyle(
                                fontSize: 14,
                                color: Colors.grey.shade700,
                              ),
                            ),
                          ],
                          const SizedBox(height: 6),
                          Text(
                            '往 ${route.destEn.isNotEmpty ? route.destEn : route.destZh} (${route.boundLabel})',
                            style: TextStyle(
                              fontSize: 13,
                              color: Colors.grey.shade700,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                'Stop code: ${stop.stopCode}',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.grey.shade600,
                                ),
                              ),
                              if (prefs != null)
                                IconButton(
                                  key: const Key('stop_eta_home_button'),
                                  visualDensity: VisualDensity.compact,
                                  tooltip: isHome ? '清除屋企車站' : '設為屋企車站',
                                  onPressed: () =>
                                      prefs.setHomeStop(isHome ? null : favStop),
                                  icon: Icon(
                                    isHome ? Icons.home : Icons.home_outlined,
                                    size: 18,
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (!_loading && res != null && res.entries.isNotEmpty) ...[
              const SizedBox(height: 12),
              Card(
                key: const Key('stop_eta_multi_summary_card'),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  child: Row(
                    children: [
                      ServiceStatusIndicator(
                        tone: res.status == EtaStatus.error
                            ? ServiceStatusTone.red
                            : (res.entries.any((e) => e.isDelayed)
                                ? ServiceStatusTone.amber
                                : ServiceStatusTone.normal),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '${res.entries.take(3).map((e) => e.etaTime != null ? e.etaTime!.difference(_now()).inMinutes.clamp(0, 180) : null).whereType<int>().join(' · ')} 分',
                          key: const Key('stop_eta_multi_minutes'),
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                            color: Color(0xFF0F2D46),
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '重新整理到站時間',
                        onPressed: _loadEta,
                        icon: const Icon(Icons.refresh, size: 20),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 16),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 40),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (res != null) ...[
              () {
                final age = etaAge(res, now: _now());
                final trustStale = isEtaTrustStale(res, now: _now());
                final sourceLabel = etaSourceKindLabel(res);
                final ageLabel = formatEtaAgeLabel(age);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      alignment: WrapAlignment.spaceBetween,
                      children: [
                        EtaStatusChip(status: res.status),
                        Text(
                          sourceLabel,
                          key: const Key('stop_eta_source_kind'),
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: trustStale
                                ? Colors.grey.shade500
                                : HopHkTheme.primaryInk,
                          ),
                        ),
                        Text(
                          '$ageLabel · ${_formatHktClock(res.dataTimestamp ?? res.fetchedAt)}',
                          key: const Key('stop_eta_age_label'),
                          style: TextStyle(
                            fontSize: 12,
                            color: trustStale
                                ? Colors.grey.shade500
                                : Colors.grey.shade600,
                          ),
                        ),
                      ],
                    ),
                    if (_lastRefreshError != null) ...[
                      const SizedBox(height: 8),
                      Container(
                        key: const Key('stop_eta_refresh_error'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF2F2),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: const Color(0xFFFECACA)),
                        ),
                        child: Text(
                          _lastRefreshError!,
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFF991B1B),
                          ),
                        ),
                      ),
                    ],
                    if (trustStale) ...[
                      const SizedBox(height: 10),
                      Container(
                        key: const Key('stop_eta_stale_banner'),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFFF7ED),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0xFFFDBA74)),
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.warning_amber_rounded,
                              color: Color(0xFF9A3412),
                              size: 18,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                res.isStale
                                    ? 'Operator timestamp is stale (>5 min old). Pull to refresh.'
                                    : 'ETA data is >2 min old (stale). Pull to refresh.',
                                style: const TextStyle(
                                  color: Color(0xFF9A3412),
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    if (res.status == EtaStatus.staticOnly)
                      _buildStaticOnlyCard(res)
                    else if (res.status == EtaStatus.error)
                      _buildErrorCard(res)
                    else if (res.entries.isEmpty)
                      _buildEmptyCard(res)
                    else ...[
                      Opacity(
                        key: const Key('stop_eta_entries_opacity'),
                        opacity: trustStale ? 0.62 : 1.0,
                        child: Column(
                          children: [
                            ...res.entries.asMap().entries.map(
                              (kv) => Padding(
                                padding: const EdgeInsets.only(bottom: 10),
                                child: _buildEtaEntryCard(
                                  kv.key + 1,
                                  kv.value,
                                  trustStale,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (res.message != null && res.message!.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 2, left: 4),
                          child: Text(
                            res.message!,
                            key: const Key('stop_eta_attribution'),
                            style: TextStyle(
                              fontSize: 11,
                              color: Colors.grey.shade600,
                            ),
                          ),
                        ),
                    ],
                  ],
                );
              }(),
            ],
            if (widget.firstLast.isNotEmpty) ...[
              const SizedBox(height: 16),
              _buildFirstLastCard(),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildEtaEntryCard(int idx, EtaEntry entry, bool parentStale) {
    final entryStatus = parentStale
        ? EtaStatus.stale
        : (entry.isScheduled ? EtaStatus.scheduled : EtaStatus.live);
    final large = HopHkTheme.isLargeText(context);
    final countdownWidget = Text(
      entry.formattedCountdown,
      style: const TextStyle(
        fontSize: 20,
        fontWeight: FontWeight.w800,
        color: Color(0xFF0F2D46),
      ),
    );
    final destText = entry.destinationEn.isNotEmpty
        ? entry.destinationEn
        : entry.destinationZh;
    final metaWrap = Wrap(
      spacing: 10,
      runSpacing: 4,
      children: [
        if (entry.etaTime != null)
          Text(
            _formatHktClock(entry.etaTime),
            style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
          ),
        if (entry.platform != null)
          Text(
            'Platform ${entry.platform}',
            style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
          ),
        if (entry.trainLength != null)
          Text(
            '${entry.trainLength}-car',
            style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
          ),
        if (entry.isDelayed)
          const Text(
            'Delayed',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: Color(0xFFB91C1C),
            ),
          ),
      ],
    );
    final avatar = CircleAvatar(
      radius: 15,
      backgroundColor: const Color(0xFFE2E8F0),
      child: Text(
        '$idx',
        style: const TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w700,
          color: Color(0xFF0F2D46),
        ),
      ),
    );
    if (large) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 10,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  avatar,
                  countdownWidget,
                  EtaStatusChip(status: entryStatus),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                destText,
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 4),
              metaWrap,
              if (entry.remarkEn != null && entry.remarkEn!.isNotEmpty) ...[
                const SizedBox(height: 3),
                Text(
                  entry.remarkEn!,
                  style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
                ),
              ],
            ],
          ),
        ),
      );
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: [
            avatar,
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          destText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      EtaStatusChip(status: entryStatus),
                    ],
                  ),
                  const SizedBox(height: 4),
                  metaWrap,
                  if (entry.remarkEn != null && entry.remarkEn!.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      entry.remarkEn!,
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.grey.shade600,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
            countdownWidget,
          ],
        ),
      ),
    );
  }

  Widget _buildStaticOnlyCard(EtaResult res) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.info_outline, color: Color(0xFF334155)),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Static Schedule Only',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              res.message ??
                  'Live ETA is not published under Tier-A open data for this route.',
              style: TextStyle(color: Colors.grey.shade700),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorCard(EtaResult res) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.error_outline, color: Color(0xFF991B1B)),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Live ETA Unavailable',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF991B1B),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              res.message ?? 'Could not fetch live ETA.',
              style: TextStyle(color: Colors.grey.shade800),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _loadEta,
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('Retry'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyCard(EtaResult res) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          res.message ?? 'No upcoming departures reported.',
          style: TextStyle(color: Colors.grey.shade700),
        ),
      ),
    );
  }

  Widget _buildFirstLastCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'First / Last Scheduled Service',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            ...widget.firstLast.map(
              (fl) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      fl.dayType,
                      style: TextStyle(
                        fontSize: 13,
                        color: Colors.grey.shade700,
                      ),
                    ),
                    Text(
                      '${fl.firstTime} – ${fl.lastTime}',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
