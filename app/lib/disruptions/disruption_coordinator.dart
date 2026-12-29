// Fault-isolated coordinator for Tier-A live traffic & MTR disruption overlays (T17).
//
// Rules:
// - Fetches ONLY on explicit `refresh()` (planner open / plan action) — NO background polling.
// - Timeout <= 6s (default 5s), minimum refresh cache 2 minutes.
// - Offline/error/timeout/malformed XML -> `DisruptionSnapshot.empty()` (never blocks routing
//   or retains stale penalties).
// - Strict TTL enforcement at evaluation time via `snapshot.activeAt(now)` & `DisruptionOverlay`.

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../routing/disruption_overlay.dart';
import 'disruption_models.dart';
import 'td_traffic_news_parser.dart';

typedef DisruptionClockFn = DateTime Function();

class DisruptionCoordinator {
  DisruptionCoordinator({
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 5),
    this.minRefreshInterval = const Duration(minutes: 2),
    this.feedUrl = defaultFeedUrl,
    DisruptionClockFn? now,
  }) : assert(timeout <= const Duration(seconds: 6), 'Disruption timeout must be <= 6s'),
       _ownsClient = httpClient == null,
       _client = httpClient ?? http.Client(),
       _now = now ?? DateTime.now;

  static const String defaultFeedUrl =
      'https://www.td.gov.hk/en/special_news/trafficnews.xml';
  static const String fallbackFeedUrl =
      'https://www.td.gov.hk/tc/special_news/trafficnews.xml';
  static const String v1SpecialNewsFeedUrl =
      'https://resource.data.one.gov.hk/td/en/specialtrafficnews.xml';
  static const String userAgent = 'HopHK-Transit/0.1 (Tier-A traffic news)';

  final bool _ownsClient;
  final http.Client _client;
  final Duration timeout;
  final Duration minRefreshInterval;
  final String feedUrl;
  final DisruptionClockFn _now;

  DisruptionSnapshot? _cached;
  DateTime? _lastFetchAttemptUtc;
  final Map<String, TrafficIncident> _mtrEtaSignals = {};

  DateTime get currentNow => _now().toUtc();

  DisruptionSnapshot get currentSnapshot {
    final nowUtc = currentNow;
    _pruneExpiredSignals(nowUtc);
    final base = _cached ?? DisruptionSnapshot.empty(nowUtc);
    final prunedBase = _filterActiveSnapshot(base, nowUtc);
    return prunedBase.mergeWithExtraIncidents(
      _mtrEtaSignals.values.toList(growable: false),
      nowUtc,
    );
  }

  /// Returns active notices (disruptions or special arrangements) matching
  /// [routeCode] at [atTime] (defaults to [currentNow]).
  List<TrafficIncident> incidentsForRoute(
    String operatorCode,
    String routeCode, {
    DateTime? atTime,
  }) {
    final evalUtc = (atTime ?? currentNow).toUtc();
    final snap = currentSnapshot;
    final normOp = operatorCode.trim().toUpperCase();
    if (normOp != 'MTR' && normOp != 'AEL' && normOp != 'LRT') {
      return const [];
    }
    return snap
        .activeAt(evalUtc)
        .where((inc) => inc.isRail && inc.matchesRailLine(routeCode))
        .toList(growable: false);
  }

  Future<List<TrafficIncident>> _fetchAndParse(
    String url,
    DateTime nowUtc, {
    required String sourceId,
  }) async {
    final resp = await _client.get(
      Uri.parse(url),
      headers: const {
        'Accept': 'application/xml, text/xml',
        'User-Agent': userAgent,
      },
    ).timeout(timeout);
    if (resp.statusCode != 200) {
      throw http.ClientException('HTTP ${resp.statusCode}', Uri.parse(url));
    }
    final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
    return TdTrafficNewsParser.parseXml(
      body,
      fetchedAtUtc: nowUtc,
      nowUtc: nowUtc,
      sourceId: sourceId,
    );
  }

  static List<TrafficIncident> _mergeAndDedupe(List<TrafficIncident> items) {
    final byId = <String, TrafficIncident>{};
    final byContentKey = <String, String>{};
    for (final inc in items) {
      final normContent =
          (inc.contentCn.isNotEmpty ? inc.contentCn : inc.contentEn)
              .replaceAll(RegExp(r'\s+'), '')
              .toLowerCase();
      final contentKey =
          normContent.length > 48 ? normContent.substring(0, 48) : normContent;
      final existingKey =
          contentKey.isNotEmpty ? byContentKey[contentKey] : null;
      final key = byId.containsKey(inc.id)
          ? inc.id
          : (existingKey ?? inc.id);
      final prev = byId[key];
      if (prev == null || inc.observedAtUtc.isAfter(prev.observedAtUtc)) {
        byId[key] = inc;
        if (contentKey.isNotEmpty) {
          byContentKey[contentKey] = key;
        }
      }
    }
    final merged = byId.values.toList(growable: false);
    merged.sort((a, b) {
      final c = b.observedAtUtc.compareTo(a.observedAtUtc);
      if (c != 0) return c;
      return a.id.compareTo(b.id);
    });
    return merged;
  }

  /// Fetches TD Special Traffic News XML if [force] is true or the 2-minute
  /// min-refresh cache window has elapsed. Fault-isolated: never throws.
  Future<DisruptionSnapshot> refresh({bool force = false}) async {
    final nowUtc = _now().toUtc();
    _pruneExpiredSignals(nowUtc);

    if (!force &&
        _cached != null &&
        _lastFetchAttemptUtc != null &&
        nowUtc.difference(_lastFetchAttemptUtc!) < minRefreshInterval) {
      return currentSnapshot;
    }

    _lastFetchAttemptUtc = nowUtc;
    try {
      final collected = <TrafficIncident>[];
      var anySucceeded = false;

      // Primary v2 feed (with TC fallback when using default URL).
      try {
        final v2 = await _fetchAndParse(
          feedUrl,
          nowUtc,
          sourceId: 'td_special_traffic_news_v2_en',
        );
        collected.addAll(v2);
        anySucceeded = true;
      } catch (_) {
        if (feedUrl == defaultFeedUrl) {
          try {
            final tc = await _fetchAndParse(
              fallbackFeedUrl,
              nowUtc,
              sourceId: 'td_special_traffic_news_v2_tc',
            );
            collected.addAll(tc);
            anySucceeded = true;
          } catch (_) {
            // Continue to v1 special-news feed.
          }
        }
      }

      // Secondary v1 feed contains festive/special transport arrangements,
      // ferry adjustments, and planned roadworks omitted from v2.
      if (feedUrl == defaultFeedUrl) {
        try {
          final v1 = await _fetchAndParse(
            v1SpecialNewsFeedUrl,
            nowUtc,
            sourceId: 'td_special_traffic_news_v1',
          );
          collected.addAll(v1);
          anySucceeded = true;
        } catch (_) {
          // Keep whatever v2 succeeded with.
        }
      }

      if (!anySucceeded) {
        _cached = DisruptionSnapshot.empty(nowUtc, isOfflineOrError: true);
        return currentSnapshot;
      }

      final incidents = _mergeAndDedupe(collected);
      final notices = <DisruptionNotice>[];
      for (final inc in incidents) {
        final n = inc.toRoutingNotice();
        if (n != null) notices.add(n);
      }

      _cached = DisruptionSnapshot(
        fetchedAtUtc: nowUtc,
        incidents: incidents,
        overlay: DisruptionOverlay(notices: notices),
        isOfflineOrError: false,
      );
      return currentSnapshot;
    } catch (_) {
      // Fault-isolated: offline/timeout never leaves stale penalties stuck active.
      _cached = DisruptionSnapshot.empty(nowUtc, isOfflineOrError: true);
      return currentSnapshot;
    }
  }

  /// Records a conservative `delayed` signal derived from `mtr_next_train`
  /// `isdelay == 'Y'` (15m TTL; NEVER emits `suspended` from `isdelay` alone).
  void recordMtrDelaySignal({
    required String lineCode,
    required String operatorCode,
    required bool isDelay,
  }) {
    final nowUtc = _now().toUtc();
    _pruneExpiredSignals(nowUtc);
    final inc = TdTrafficNewsParser.fromMtrDelaySignal(
      lineCode: lineCode,
      operatorCode: operatorCode,
      isDelay: isDelay,
      observedAtUtc: nowUtc,
    );
    if (inc != null) {
      _mtrEtaSignals[inc.id] = inc;
    }
  }

  void _pruneExpiredSignals(DateTime nowUtc) {
    _mtrEtaSignals.removeWhere((_, inc) => !inc.isActiveAt(nowUtc));
  }

  DisruptionSnapshot _filterActiveSnapshot(
    DisruptionSnapshot snap,
    DateTime nowUtc,
  ) {
    final active = snap.activeAt(nowUtc);
    final notices = <DisruptionNotice>[];
    for (final inc in active) {
      final n = inc.toRoutingNotice();
      if (n != null) notices.add(n);
    }
    return DisruptionSnapshot(
      fetchedAtUtc: snap.fetchedAtUtc,
      incidents: active,
      overlay: DisruptionOverlay(notices: notices),
      isOfflineOrError: snap.isOfflineOrError,
      attributionText: snap.attributionText,
    );
  }

  void dispose() {
    if (_ownsClient) {
      _client.close();
    }
  }
}
