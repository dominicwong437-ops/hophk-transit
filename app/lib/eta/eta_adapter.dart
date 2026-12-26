import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import 'eta_models.dart';
import 'tram_ferry_mappings.dart';

typedef ClockFn = DateTime Function();

/// Base interface and shared Tier-A helpers for direct ETA adapters.
abstract class EtaAdapter {
  const EtaAdapter();

  String get adapterId;

  Future<EtaResult> fetchEta(
    EtaQuery query, {
    required http.Client client,
    required Duration timeout,
    required Duration staleThreshold,
    required ClockFn now,
  });
}

/// Runtime enforcement of Tier-A-only ETA API hosts from `pipeline/source_register.yaml`.
///
/// Explicitly forbids unverified/gap/audited-none ferry hosts (HKKF, Fortune, Star Ferry).
/// HK Tramways (`api.hktramways.com`) is isolated under [TramExceptionEtaGuard] per Doll `seq 66`.
class TierAEtaGuard {
  TierAEtaGuard._();

  static const Set<String> allowedEtaHosts = {
    'data.etabus.gov.hk',
    'rt.data.gov.hk',
    'data.etagmb.gov.hk',
    'www.sunferry.com.hk',
    'www.hkkfeta.com',
  };

  static const Set<String> staticOnlyOperators = {
    'LRTFeeder',
  };

  static Uri assertTierAUri(Uri uri) {
    if (uri.scheme != 'https' ||
        !allowedEtaHosts.contains(uri.host.toLowerCase())) {
      throw StateError('Blocked non-Tier-A ETA host: $uri');
    }
    return uri;
  }

  static bool isStaticOnly(EtaQuery query) {
    if (staticOnlyOperators.contains(query.operatorCode)) return true;
    final op = query.operatorCode.trim().toUpperCase();
    // Mapped TRAM stops use the Doll-approved B_eta_exception adapter (seq 66);
    // unmapped stops fail closed to Static Only.
    if (op == 'TRAM') {
      return !isTramEtaSupported(query.stopCode);
    }
    // Only the 16 verified Tier-A directed ferry routes (Sun Ferry 8 + HKKF 8, pier-guarded on 7014)
    // support live ETA; all other ferries (Fortune/inter-island gap, Star Ferry/Kaito audited-none) fail closed.
    if (op == 'FERRY') {
      return !isFerryEtaSupported(
        query.routeCode,
        query.bound,
        stopCode: query.stopCode,
      );
    }
    return !query.hasEta;
  }
}

/// Timestamp parsing and staleness helpers for Hong Kong transit ETA payloads.
class EtaTimeHelper {
  EtaTimeHelper._();

  static final RegExp _tzSuffixRe = RegExp(r'(Z|[+-]\d{2}:?\d{2})$');

  /// Parses ISO-8601 (with offset) or bare Hong Kong Time strings
  /// (`YYYY-MM-DD HH:mm:ss` or `YYYY/MM/DD HH:mm`) into a UTC [DateTime].
  static DateTime? parseHkt(Object? raw) {
    if (raw is! String) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == '-' || trimmed == 'null') return null;

    var normalized = trimmed.replaceAll('/', '-').replaceFirst(' ', 'T');
    // Pad HH:mm to HH:mm:00 if seconds omitted (e.g. MTR Bus "2026/12/26 10:22").
    if (RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}$').hasMatch(normalized)) {
      normalized = '$normalized:00';
    }
    if (!_tzSuffixRe.hasMatch(normalized)) {
      normalized = '$normalized+08:00';
    }
    try {
      return DateTime.parse(normalized).toUtc();
    } on FormatException {
      return null;
    }
  }

  static int? minutesUntil(DateTime? targetUtc, DateTime nowUtc) {
    if (targetUtc == null) return null;
    final diffSec = targetUtc.difference(nowUtc).inSeconds;
    if (diffSec <= 0) return 0;
    return (diffSec / 60).floor();
  }

  static bool isTimestampStale(
    DateTime? dataTimestampUtc,
    DateTime nowUtc,
    Duration threshold,
  ) {
    if (dataTimestampUtc == null) return false;
    final age = nowUtc.difference(dataTimestampUtc);
    return age > threshold;
  }

  static bool isScheduledRemark(String? rmkEn, String? rmkZh) {
    final en = (rmkEn ?? '').toLowerCase();
    final zh = rmkZh ?? '';
    return en.contains('scheduled') ||
        en.contains('not yet departed') ||
        zh.contains('原定班次') ||
        zh.contains('未開出') ||
        zh.contains('預定');
  }

  /// Derives aggregate [EtaStatus] from entries and staleness.
  static EtaStatus deriveStatus({
    required List<EtaEntry> entries,
    required bool isStale,
  }) {
    if (isStale) return EtaStatus.stale;
    if (entries.isEmpty) return EtaStatus.noService;
    final allScheduled = entries.every((e) => e.isScheduled);
    return allScheduled ? EtaStatus.scheduled : EtaStatus.live;
  }

  /// Shared JSON HTTP GET helper with Tier-A host check and timeout.
  static Future<Map<String, dynamic>> getJson(
    http.Client client,
    Uri uri, {
    required Duration timeout,
  }) async {
    TierAEtaGuard.assertTierAUri(uri);
    final resp = await client
        .get(
          uri,
          headers: const {
            'Accept': 'application/json',
            'User-Agent': 'HopHK-Transit/${AppConfig.appVersion}',
          },
        )
        .timeout(timeout);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw HttpException('HTTP ${resp.statusCode}', uri: uri);
    }
    final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Expected JSON object');
    }
    return decoded;
  }

  /// Shared JSON HTTP POST helper with Tier-A host check and timeout.
  static Future<Map<String, dynamic>> postJson(
    http.Client client,
    Uri uri, {
    required Map<String, dynamic> body,
    required Duration timeout,
  }) async {
    TierAEtaGuard.assertTierAUri(uri);
    final resp = await client
        .post(
          uri,
          headers: const {
            'Accept': 'application/json',
            'Content-Type': 'application/json',
            'User-Agent': 'HopHK-Transit/${AppConfig.appVersion}',
          },
          body: jsonEncode(body),
        )
        .timeout(timeout);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw HttpException('HTTP ${resp.statusCode}', uri: uri);
    }
    final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Expected JSON object');
    }
    return decoded;
  }
}
