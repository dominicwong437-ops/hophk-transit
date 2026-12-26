import 'dart:convert';

import 'package:http/http.dart' as http;

import '../routing/routing.dart';

/// Official Tier-A HKO Open Data warning summary endpoint (DATA.GOV.HK Terms,
/// no API key, no scraping).
const String kHkoWarningSummaryUrl =
    'https://data.weather.gov.hk/weatherAPI/opendata/weather.php?dataType=warnsum&lang=en';

/// Parsed Hong Kong Observatory warning state for Typhoon Island-Return (T22).
class TyphoonWarningState {
  const TyphoonWarningState({
    required this.isT8OrAbove,
    required this.isTyphoonSignalActive,
    required this.isRainstormActive,
    this.isUnavailable = false,
    this.typhoonCode,
    this.typhoonName,
    this.rainstormCode,
    this.fetchedAtUtc,
    this.isFromCache = false,
  });

  static const TyphoonWarningState clear = TyphoonWarningState(
    isT8OrAbove: false,
    isTyphoonSignalActive: false,
    isRainstormActive: false,
  );

  /// Explicit unknown/unavailable state when HKO fetch fails and no cache exists.
  static const TyphoonWarningState unavailable = TyphoonWarningState(
    isT8OrAbove: false,
    isTyphoonSignalActive: false,
    isRainstormActive: false,
    isUnavailable: true,
  );

  final bool isT8OrAbove;
  final bool isTyphoonSignalActive;
  final bool isRainstormActive;
  final bool isUnavailable;
  final String? typhoonCode;
  final String? typhoonName;
  final String? rainstormCode;
  final DateTime? fetchedAtUtc;
  final bool isFromCache;

  bool get hasAnyAdvisory => isTyphoonSignalActive || isRainstormActive;

  String get shortLabel {
    if (isUnavailable) return 'Warning status unavailable';
    if (isT8OrAbove) {
      return typhoonName ?? typhoonCode ?? 'Typhoon Signal No. 8+';
    }
    if (isTyphoonSignalActive) {
      return typhoonName ?? typhoonCode ?? 'Typhoon Signal';
    }
    if (isRainstormActive) {
      return rainstormCode ?? 'Rainstorm Warning';
    }
    return 'No active warning';
  }
}

/// Advisory attached to an itinerary during T8+ / ferry-suspension conditions.
class TyphoonItineraryAdvisory {
  const TyphoonItineraryAdvisory({
    required this.hasFerryLeg,
    required this.hasExposedOutdoorWalk,
    required this.isDemoted,
    required this.isShelteredFallback,
    required this.warnings,
    this.lastSailingTime,
  });

  final bool hasFerryLeg;
  final bool hasExposedOutdoorWalk;
  final bool isDemoted;
  final bool isShelteredFallback;
  final List<String> warnings;
  final String? lastSailingTime;
}

/// Evaluates whether an itinerary carries ferry/exposed-walk risk under a
/// [TyphoonWarningState], without ever claiming live ferry status unless
/// [hasVerifiedFerryLiveStatus] is explicitly true.
TyphoonItineraryAdvisory evaluateTyphoonReturn({
  required JourneyItinerary itinerary,
  required TyphoonWarningState warning,
  bool ferrySuspended = false,
  bool hasVerifiedFerryLiveStatus = false,
  String? lastSailingTime,
}) {
  final hasFerry = itinerary.legs.any(
    (l) => l is TransitLeg && l.operatorCode.toUpperCase() == 'FERRY',
  );
  final hasExposedWalk = itinerary.legs.any(
    (l) => l is WalkLeg && !l.isMtrInterchange && l.distanceMeters >= 150,
  );
  final activeRisk = warning.isT8OrAbove || ferrySuspended;
  if (!activeRisk) {
    return TyphoonItineraryAdvisory(
      hasFerryLeg: hasFerry,
      hasExposedOutdoorWalk: hasExposedWalk,
      isDemoted: false,
      isShelteredFallback: false,
      warnings: const [],
      lastSailingTime: lastSailingTime,
    );
  }

  final warnings = <String>[];
  if (hasFerry) {
    if (ferrySuspended) {
      warnings.add('Ferry suspended · 渡輪停航');
    } else if (!hasVerifiedFerryLiveStatus) {
      warnings.add('T8+ ferry risk (live ferry status unavailable) · 渡輪停航風險');
    } else {
      warnings.add('T8+ ferry risk · 渡輪停航風險');
    }
    if (lastSailingTime != null && lastSailingTime.isNotEmpty) {
      warnings.add('Last sailing: $lastSailingTime');
    }
  }
  if (hasExposedWalk) {
    warnings.add('Exposed outdoor walk · 戶外步行風險');
  }

  return TyphoonItineraryAdvisory(
    hasFerryLeg: hasFerry,
    hasExposedOutdoorWalk: hasExposedWalk,
    isDemoted: hasFerry,
    isShelteredFallback: !hasFerry && !hasExposedWalk,
    warnings: warnings,
    lastSailingTime: lastSailingTime,
  );
}

/// Fault-isolated, TTL-cached client for HKO `warnsum` (Tier-A DATA.GOV.HK).
/// Fails open to [TyphoonWarningState.clear] when offline or malformed.
class TyphoonWarningService {
  TyphoonWarningService({
    http.Client? httpClient,
    DateTime Function()? clock,
    this.cacheTtl = const Duration(minutes: 5),
    this.timeout = const Duration(seconds: 6),
  }) : _httpClient = httpClient ?? http.Client(),
       _clock = clock ?? DateTime.now;

  final http.Client _httpClient;
  final DateTime Function() _clock;
  final Duration cacheTtl;
  final Duration timeout;

  TyphoonWarningState? _cached;
  DateTime? _cachedAtUtc;

  static TyphoonWarningState parseWarningSummaryJson(
    String rawBody, {
    DateTime? fetchedAtUtc,
  }) {
    final decoded = jsonDecode(rawBody);
    if (decoded is! Map<String, dynamic>) {
      return TyphoonWarningState.clear;
    }
    String? tcCode;
    String? tcName;
    String? tcAction;
    String? rainCode;
    String? rainAction;

    final wtc = decoded['WTCSGNL'];
    if (wtc is Map<String, dynamic>) {
      tcCode = (wtc['code'] as String?)?.trim().toUpperCase();
      tcName = (wtc['name'] as String?)?.trim();
      tcAction = (wtc['actionCode'] as String?)?.trim().toUpperCase();
    }
    final wrain = decoded['WRAIN'];
    if (wrain is Map<String, dynamic>) {
      rainCode = (wrain['code'] as String?)?.trim().toUpperCase();
      rainAction = (wrain['actionCode'] as String?)?.trim().toUpperCase();
    }

    final isTcActive = tcCode != null &&
        tcCode.isNotEmpty &&
        tcCode != 'CANCEL' &&
        tcAction != 'CANCEL';
    final isT8Plus = isTcActive &&
        (tcCode.startsWith('TC8') || tcCode == 'TC9' || tcCode == 'TC10');
    final isRainActive = rainCode != null &&
        rainCode.isNotEmpty &&
        rainCode != 'CANCEL' &&
        rainAction != 'CANCEL';

    return TyphoonWarningState(
      isT8OrAbove: isT8Plus,
      isTyphoonSignalActive: isTcActive,
      isRainstormActive: isRainActive,
      typhoonCode: isTcActive ? tcCode : null,
      typhoonName: isTcActive ? tcName : null,
      rainstormCode: isRainActive ? rainCode : null,
      fetchedAtUtc: fetchedAtUtc,
    );
  }

  Future<TyphoonWarningState> fetchWarningSummary({bool forceRefresh = false}) async {
    final now = _clock().toUtc();
    if (!forceRefresh &&
        _cached != null &&
        _cachedAtUtc != null &&
        now.difference(_cachedAtUtc!) < cacheTtl) {
      return TyphoonWarningState(
        isT8OrAbove: _cached!.isT8OrAbove,
        isTyphoonSignalActive: _cached!.isTyphoonSignalActive,
        isRainstormActive: _cached!.isRainstormActive,
        isUnavailable: _cached!.isUnavailable,
        typhoonCode: _cached!.typhoonCode,
        typhoonName: _cached!.typhoonName,
        rainstormCode: _cached!.rainstormCode,
        fetchedAtUtc: _cachedAtUtc,
        isFromCache: true,
      );
    }

    try {
      final resp = await _httpClient
          .get(Uri.parse(kHkoWarningSummaryUrl))
          .timeout(timeout);
      if (resp.statusCode != 200) {
        return _cached ?? TyphoonWarningState.unavailable;
      }
      final parsed = parseWarningSummaryJson(resp.body, fetchedAtUtc: now);
      _cached = parsed;
      _cachedAtUtc = now;
      return parsed;
    } catch (_) {
      return _cached ?? TyphoonWarningState.unavailable;
    }
  }
}
