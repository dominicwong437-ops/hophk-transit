import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import 'adapters/ctb_eta_adapter.dart';
import 'adapters/gmb_eta_adapter.dart';
import 'adapters/hkkf_eta_adapter.dart';
import 'adapters/kmb_eta_adapter.dart';
import 'adapters/lrt_eta_adapter.dart';
import 'adapters/mtr_bus_eta_adapter.dart';
import 'adapters/mtr_eta_adapter.dart';
import 'adapters/nlb_eta_adapter.dart';
import 'adapters/sun_ferry_eta_adapter.dart';
import 'adapters/tram_eta_adapter.dart';
import 'eta_adapter.dart';
import 'eta_models.dart';
import 'tram_ferry_mappings.dart';

/// Coordinates direct Tier-A ETA lookups (plus Doll-approved HK Tramways `B_eta_exception`).
///
/// Guarantees:
/// - Unmapped TRAM/FERRY stops/routes and LRTFeeder immediately return [EtaStatus.staticOnly]
///   with ZERO network requests.
/// - Per-request timeout enforcement.
/// - Per-operator fault isolation: exceptions or timeouts in one operator never
///   propagate or disrupt concurrent requests for other operators.
class EtaCoordinator {
  EtaCoordinator({
    http.Client? httpClient,
    this.timeout = AppConfig.etaHttpTimeout,
    this.staleThreshold = AppConfig.etaStaleThreshold,
    ClockFn? clock,
    KmbEtaAdapter? kmbAdapter,
    CtbEtaAdapter? ctbAdapter,
    NlbEtaAdapter? nlbAdapter,
    GmbEtaAdapter? gmbAdapter,
    MtrEtaAdapter? mtrAdapter,
    LrtEtaAdapter? lrtAdapter,
    MtrBusEtaAdapter? mtrBusAdapter,
    TramEtaAdapter? tramAdapter,
    SunFerryEtaAdapter? sunFerryAdapter,
    HkkfEtaAdapter? hkkfAdapter,
  }) : _httpClient = httpClient ?? http.Client(),
       _ownsClient = httpClient == null,
       _clock = clock ?? DateTime.now,
       _kmbAdapter = kmbAdapter ?? const KmbEtaAdapter(),
       _ctbAdapter = ctbAdapter ?? const CtbEtaAdapter(),
       _nlbAdapter = nlbAdapter ?? NlbEtaAdapter(),
       _gmbAdapter = gmbAdapter ?? const GmbEtaAdapter(),
       _mtrAdapter = mtrAdapter ?? const MtrEtaAdapter(),
       _lrtAdapter = lrtAdapter ?? const LrtEtaAdapter(),
       _mtrBusAdapter = mtrBusAdapter ?? const MtrBusEtaAdapter(),
       _tramAdapter = tramAdapter ?? TramEtaAdapter(),
       _sunFerryAdapter = sunFerryAdapter ?? SunFerryEtaAdapter(),
       _hkkfAdapter = hkkfAdapter ?? HkkfEtaAdapter();

  final http.Client _httpClient;
  final bool _ownsClient;
  final Duration timeout;
  final Duration staleThreshold;
  final ClockFn _clock;

  final KmbEtaAdapter _kmbAdapter;
  final CtbEtaAdapter _ctbAdapter;
  final NlbEtaAdapter _nlbAdapter;
  final GmbEtaAdapter _gmbAdapter;
  final MtrEtaAdapter _mtrAdapter;
  final LrtEtaAdapter _lrtAdapter;
  final MtrBusEtaAdapter _mtrBusAdapter;
  final TramEtaAdapter _tramAdapter;
  final SunFerryEtaAdapter _sunFerryAdapter;
  final HkkfEtaAdapter _hkkfAdapter;

  /// Resolves the appropriate ETA adapter for [query], or `null` if static-only/unsupported.
  EtaAdapter? resolveAdapter(EtaQuery query) {
    if (TierAEtaGuard.isStaticOnly(query)) return null;
    final op = query.operatorCode.trim();
    switch (op) {
      case 'KMB':
      case 'LWB':
        return _kmbAdapter;
      case 'CTB':
        return _ctbAdapter;
      case 'KMB+CTB':
      case 'LWB+CTB':
        // Dispatch joint-op routes according to stop_uid operator prefix.
        if (query.stopUid.startsWith('CTB:')) return _ctbAdapter;
        return _kmbAdapter;
      case 'NLB':
        return _nlbAdapter;
      case 'GMB':
        return _gmbAdapter;
      case 'MTR':
      case 'AEL':
        return _mtrAdapter;
      case 'LRT':
        return _lrtAdapter;
      case 'MTR_BUS':
        return _mtrBusAdapter;
      case 'TRAM':
        return _tramAdapter;
      case 'FERRY':
        if (isSunFerryEtaSupported(query.routeCode, query.bound)) {
          return _sunFerryAdapter;
        }
        if (isHkkfEtaSupported(
          query.routeCode,
          query.bound,
          stopCode: query.stopCode,
        )) {
          return _hkkfAdapter;
        }
        return null;
      default:
        return null;
    }
  }

  /// Fetches ETA for a single stop/route with strict fault isolation and timeout.
  Future<EtaResult> fetchEta(EtaQuery query) async {
    final nowUtc = _clock().toUtc();

    // Strict static-only short-circuit (TRAM, FERRY, LRTFeeder, has_eta == 0).
    if (TierAEtaGuard.isStaticOnly(query)) {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.staticOnly,
        entries: const [],
        fetchedAt: nowUtc,
        message: 'Static schedule only — live ETA not available for ${query.operatorCode}',
      );
    }

    final adapter = resolveAdapter(query);
    if (adapter == null) {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.error,
        entries: const [],
        fetchedAt: nowUtc,
        errorCode: 'unsupported_operator',
        message: 'No Tier-A ETA adapter for operator ${query.operatorCode}',
      );
    }

    try {
      return await adapter
          .fetchEta(
            query,
            client: _httpClient,
            timeout: timeout,
            staleThreshold: staleThreshold,
            now: _clock,
          )
          .timeout(timeout + const Duration(seconds: 1));
    } on TimeoutException {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.error,
        entries: const [],
        fetchedAt: _clock().toUtc(),
        errorCode: 'timeout',
        message: '${adapter.adapterId} ETA request timed out',
      );
    } on HttpException catch (e) {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.error,
        entries: const [],
        fetchedAt: _clock().toUtc(),
        errorCode: 'http_error',
        message: '${adapter.adapterId} ETA ${e.message}',
      );
    } on SocketException catch (e) {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.error,
        entries: const [],
        fetchedAt: _clock().toUtc(),
        errorCode: 'network_error',
        message: '${adapter.adapterId} network error: ${e.message}',
      );
    } on FormatException catch (e) {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.error,
        entries: const [],
        fetchedAt: _clock().toUtc(),
        errorCode: 'invalid_payload',
        message: '${adapter.adapterId} invalid ETA response: ${e.message}',
      );
    } catch (e) {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.error,
        entries: const [],
        fetchedAt: _clock().toUtc(),
        errorCode: 'adapter_error',
        message: '${adapter.adapterId} ETA failed: $e',
      );
    }
  }

  /// Fetches ETAs for multiple queries concurrently with full per-operator fault isolation.
  Future<List<EtaResult>> fetchBatch(List<EtaQuery> queries) {
    return Future.wait(queries.map(fetchEta));
  }

  void dispose() {
    if (_ownsClient) {
      _httpClient.close();
    }
  }
}
