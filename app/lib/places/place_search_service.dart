// Fault-isolated Tier-A Hong Kong government place/address search service (T16).
//
// Sources (registered as Tier A in `pipeline/source_register.yaml`):
// - LandsD Location Search API (`https://www.map.gov.hk/gs/api/v1.0.0/locationSearch`)
//   HK1980 Grid (x, y) converted via [Hk1980Converter]. Zero-match quirk returns HTTP 500 JSON.
// - DPO Address Lookup Service (`https://www.als.gov.hk/lookup`, Accept: application/json)
//   Native WGS84 (`Latitude`, `Longitude`) + bilingual structured address.
//
// Privacy & rate limits:
// - Query text `q` only leaves the device (never GPS location, stop history, or IDs).
// - Client-side debounce >= 300ms (default 350ms), sequence guard, timeout, bounded LRU cache.
// - Offline/error/timeout degrades gracefully; never blocks or crashes local stop search.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'hk1980_converter.dart';
import 'place_models.dart';
import 'smart_search_utils.dart';

class PlaceSearchService {
  PlaceSearchService({
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 5),
    this.debounceDuration = const Duration(milliseconds: 350),
    this.minQueryLength = 2,
    this.maxCacheEntries = 48,
    this.maxResults = 12,
    this.landsdBaseUrl = 'https://www.map.gov.hk/gs/api/v1.0.0/locationSearch',
    this.alsBaseUrl = 'https://www.als.gov.hk/lookup',
    this.enableLandsd = true,
    this.enableAls = true,
  }) : _ownsClient = httpClient == null,
       _client = httpClient ?? http.Client();

  static const String userAgent = 'HopHK-Transit/0.1 (Tier-A place search)';

  final bool _ownsClient;
  final http.Client _client;
  final Duration timeout;
  final Duration debounceDuration;
  final int minQueryLength;
  final int maxCacheEntries;
  final int maxResults;
  final String landsdBaseUrl;
  final String alsBaseUrl;
  final bool enableLandsd;
  final bool enableAls;

  final LinkedHashMap<String, PlaceSearchResponse> _cache = LinkedHashMap();
  Timer? _debounceTimer;
  int _requestSeq = 0;

  int get cacheSize => _cache.length;

  /// Clears pending debounced requests and closes owned HTTP resources.
  void dispose() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    if (_ownsClient) {
      _client.close();
    }
  }

  /// Cancels any pending debounced search (useful on sheet close / empty input).
  void cancelPending() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _requestSeq++;
  }

  /// Schedules a debounced (>=300ms default), sequence-guarded search.
  /// Stale responses from superseded queries are guaranteed not to invoke [onResult].
  void scheduleSearch(
    String rawQuery, {
    required void Function(PlaceSearchResponse response) onResult,
  }) {
    _debounceTimer?.cancel();
    final seq = ++_requestSeq;
    final trimmed = rawQuery.trim();
    if (trimmed.length < minQueryLength) {
      onResult(const PlaceSearchResponse(status: PlaceSearchStatus.tooShort));
      return;
    }

    final cacheKey = _normalizeCacheKey(trimmed);
    final cached = _cacheGet(cacheKey);
    if (cached != null) {
      onResult(cached);
      return;
    }

    final wait = debounceDuration >= const Duration(milliseconds: 300)
        ? debounceDuration
        : const Duration(milliseconds: 300);
    _debounceTimer = Timer(wait, () async {
      final res = await search(trimmed);
      if (seq != _requestSeq) return;
      onResult(res);
    });
  }

  /// Runs an immediate, fault-isolated search against enabled Tier-A endpoints.
  /// Uses bounded in-memory LRU caching; never throws.
  Future<PlaceSearchResponse> search(String rawQuery) async {
    final trimmed = rawQuery.trim();
    if (trimmed.length < minQueryLength) {
      return const PlaceSearchResponse(status: PlaceSearchStatus.tooShort);
    }

    final cacheKey = _normalizeCacheKey(trimmed);
    final cached = _cacheGet(cacheKey);
    if (cached != null) return cached;

    final outcomes = await Future.wait([
      if (enableLandsd) _fetchLandsd(trimmed),
      if (enableAls) _fetchAls(trimmed),
    ]);

    var anySucceeded = false;
    final combined = <PlaceResult>[];
    for (final outcome in outcomes) {
      if (outcome.succeeded) anySucceeded = true;
      combined.addAll(outcome.items);
    }

    if (!anySucceeded) {
      return const PlaceSearchResponse(
        status: PlaceSearchStatus.offlineOrError,
        errorMessage: 'Offline or service unavailable — showing local transit stops only.',
      );
    }

    final filtered = combined
        .where(
          (p) => !isNoiseSearchResult(
            '${p.nameEn} ${p.nameZh} ${p.addressEn} ${p.addressZh}',
          ),
        )
        .toList(growable: false);
    final deduped = _deduplicate(filtered).take(maxResults).toList(growable: false);
    final response = PlaceSearchResponse(
      status: deduped.isEmpty ? PlaceSearchStatus.empty : PlaceSearchStatus.ok,
      results: deduped,
    );
    _cachePut(cacheKey, response);
    return response;
  }

  Future<_SourceOutcome> _fetchLandsd(String query) async {
    try {
      final uri = Uri.parse(landsdBaseUrl).replace(queryParameters: {'q': query});
      final resp = await _client.get(
        uri,
        headers: const {
          'Accept': 'application/json',
          'User-Agent': userAgent,
        },
      ).timeout(timeout);

      // Verified live quirk: LandsD Location Search returns HTTP 500 JSON error
      // object (with "status":500,"error":"Internal Server Error") for zero matches.
      if (resp.statusCode == 500 && resp.body.contains('Internal Server Error')) {
        return const _SourceOutcome(succeeded: true, items: []);
      }
      if (resp.statusCode != 200) {
        return const _SourceOutcome(succeeded: false, items: []);
      }
      return _SourceOutcome(
        succeeded: true,
        items: parseLandsdJson(utf8.decode(resp.bodyBytes, allowMalformed: true)),
      );
    } catch (_) {
      return const _SourceOutcome(succeeded: false, items: []);
    }
  }

  Future<_SourceOutcome> _fetchAls(String query) async {
    try {
      final uri = Uri.parse(alsBaseUrl).replace(
        queryParameters: {'q': query, 'n': '8'},
      );
      final resp = await _client.get(
        uri,
        headers: const {
          'Accept': 'application/json',
          'Accept-Language': 'en,zh-Hant',
          'User-Agent': userAgent,
        },
      ).timeout(timeout);

      if (resp.statusCode != 200) {
        return const _SourceOutcome(succeeded: false, items: []);
      }
      return _SourceOutcome(
        succeeded: true,
        items: parseAlsJson(utf8.decode(resp.bodyBytes, allowMalformed: true)),
      );
    } catch (_) {
      return const _SourceOutcome(succeeded: false, items: []);
    }
  }

  /// Parses LandsD Location Search JSON array (HK1980 Grid `x`/`y` -> WGS84).
  /// Invalid/missing/out-of-HK coordinates are strictly dropped.
  static List<PlaceResult> parseLandsdJson(String body) {
    final dynamic decoded;
    try {
      decoded = jsonDecode(body);
    } catch (_) {
      return const [];
    }
    if (decoded is! List) return const [];

    final out = <PlaceResult>[];
    for (var i = 0; i < decoded.length; i++) {
      final row = decoded[i];
      if (row is! Map) continue;
      final x = _parseDouble(row['x']);
      final y = _parseDouble(row['y']);
      if (x == null || y == null) continue;
      final wgs = Hk1980Converter.toWgs84(northing: y, easting: x);
      if (wgs == null) continue;

      final nameEn = _clean(row['nameEN']);
      final nameZh = _clean(row['nameZH']);
      final addressEn = _clean(row['addressEN']);
      final addressZh = _clean(row['addressZH']);
      final districtEn = _clean(row['districtEN']);
      final districtZh = _clean(row['districtZH']);
      if (nameEn.isEmpty && nameZh.isEmpty && addressEn.isEmpty && addressZh.isEmpty) {
        continue;
      }
      if (!isAllowedPlaceDestination(
        nameZh: nameZh,
        nameEn: nameEn,
        addressZh: addressZh,
        addressEn: addressEn,
      )) {
        continue;
      }

      out.add(
        PlaceResult(
          id: 'landsd:${x.round()}_${y.round()}_${nameEn.isNotEmpty ? nameEn : nameZh}',
          nameEn: nameEn,
          nameZh: nameZh,
          addressEn: addressEn,
          addressZh: addressZh,
          districtEn: districtEn,
          districtZh: districtZh,
          lat: wgs.lat,
          lon: wgs.lon,
          sourceId: 'landsd_location_search',
          sourceLabel: 'LandsD',
        ),
      );
    }
    return out;
  }

  /// Parses DPO Address Lookup Service JSON output (`SuggestedAddress[]`).
  /// Prefers native WGS84 (`Latitude`/`Longitude`), falling back to HK1980 conversion
  /// only if WGS84 fields are absent. Strictly drops invalid/out-of-HK coords.
  static List<PlaceResult> parseAlsJson(String body) {
    final dynamic decoded;
    try {
      decoded = jsonDecode(body);
    } catch (_) {
      return const [];
    }
    if (decoded is! Map) return const [];
    final suggestions = decoded['SuggestedAddress'];
    if (suggestions is! List) return const [];

    final out = <PlaceResult>[];
    for (final entry in suggestions) {
      if (entry is! Map) continue;
      final addr = entry['Address'];
      if (addr is! Map) continue;
      final premises = addr['PremisesAddress'];
      if (premises is! Map) continue;
      final geo = premises['GeospatialInformation'];
      if (geo is! Map) continue;

      var lat = _parseDouble(geo['Latitude']);
      var lon = _parseDouble(geo['Longitude']);
      if (lat == null || lon == null || !Hk1980Converter.isWithinHongKongBounds(lat, lon)) {
        final northing = _parseDouble(geo['Northing']);
        final easting = _parseDouble(geo['Easting']);
        if (northing == null || easting == null) continue;
        final conv = Hk1980Converter.toWgs84(northing: northing, easting: easting);
        if (conv == null) continue;
        lat = conv.lat;
        lon = conv.lon;
      }

      final eng = premises['EngPremisesAddress'] is Map
          ? premises['EngPremisesAddress'] as Map
          : const {};
      final chi = premises['ChiPremisesAddress'] is Map
          ? premises['ChiPremisesAddress'] as Map
          : const {};

      final engBuilding = _clean(eng['BuildingName']);
      final engEstate = _nestedClean(eng['EngEstate'], 'EstateName');
      final engStreet = _formatEngStreet(eng['EngStreet']);
      final engDistrict = _nestedClean(eng['EngDistrict'], 'DcDistrict');

      final chiBuilding = _clean(chi['BuildingName']);
      final chiEstate = _nestedClean(chi['ChiEstate'], 'EstateName');
      final chiStreet = _formatChiStreet(chi['ChiStreet']);
      final chiDistrict = _nestedClean(chi['ChiDistrict'], 'DcDistrict');

      final nameEn = engBuilding.isNotEmpty
          ? engBuilding
          : (engEstate.isNotEmpty ? engEstate : engStreet);
      final nameZh = chiBuilding.isNotEmpty
          ? chiBuilding
          : (chiEstate.isNotEmpty ? chiEstate : chiStreet);
      if (nameEn.isEmpty && nameZh.isEmpty) continue;

      final addressEnParts = [
        if (engEstate.isNotEmpty && engEstate != nameEn) engEstate,
        if (engStreet.isNotEmpty) engStreet,
      ];
      final addressZhParts = [
        if (chiEstate.isNotEmpty && chiEstate != nameZh) chiEstate,
        if (chiStreet.isNotEmpty) chiStreet,
      ];
      if (!isAllowedPlaceDestination(
        nameZh: nameZh,
        nameEn: nameEn,
        addressZh: addressZhParts.join(' '),
        addressEn: addressEnParts.join(', '),
      )) {
        continue;
      }
      final geoAddr = _clean(premises['GeoAddress']);
      final score = entry['ValidationInformation'] is Map
          ? _parseDouble((entry['ValidationInformation'] as Map)['Score'])
          : null;

      out.add(
        PlaceResult(
          id: geoAddr.isNotEmpty
              ? 'als:$geoAddr'
              : 'als:${lat.toStringAsFixed(5)}_${lon.toStringAsFixed(5)}_$nameEn',
          nameEn: nameEn,
          nameZh: nameZh,
          addressEn: addressEnParts.join(', '),
          addressZh: addressZhParts.join(' '),
          districtEn: engDistrict,
          districtZh: chiDistrict,
          lat: lat,
          lon: lon,
          sourceId: 'dpo_als_lookup',
          sourceLabel: 'DPO ALS',
          score: score,
        ),
      );
    }
    return out;
  }

  static List<PlaceResult> _deduplicate(List<PlaceResult> items) {
    final byKey = <String, PlaceResult>{};
    for (final p in items) {
      final normName = (p.nameEn.isNotEmpty ? p.nameEn : p.nameZh)
          .toLowerCase()
          .replaceAll(RegExp(r'\s+'), '');
      final latBucket = (p.lat * 2000).round(); // ~55m grid bucket
      final lonBucket = (p.lon * 2000).round();
      final key = '$normName@$latBucket,$lonBucket';
      final prev = byKey[key];
      if (prev == null) {
        byKey[key] = p;
      } else {
        // Prefer richer record (bilingual name + address); tie-break to native-WGS84 DPO ALS.
        final prevScore = _richness(prev);
        final curScore = _richness(p);
        if (curScore > prevScore ||
            (curScore == prevScore &&
                p.sourceId == 'dpo_als_lookup' &&
                prev.sourceId != 'dpo_als_lookup')) {
          byKey[key] = p;
        }
      }
    }
    return byKey.values.toList(growable: false);
  }

  static int _richness(PlaceResult p) {
    var s = 0;
    if (p.nameEn.isNotEmpty) s += 2;
    if (p.nameZh.isNotEmpty) s += 2;
    if (p.addressEn.isNotEmpty) s += 2;
    if (p.addressZh.isNotEmpty) s += 1;
    if (p.districtEn.isNotEmpty || p.districtZh.isNotEmpty) s += 1;
    return s;
  }

  PlaceSearchResponse? _cacheGet(String key) {
    final hit = _cache.remove(key);
    if (hit == null) return null;
    // Re-insert at tail (MRU).
    _cache[key] = hit;
    return PlaceSearchResponse(
      status: hit.status,
      results: hit.results,
      fromCache: true,
      attributionText: hit.attributionText,
    );
  }

  void _cachePut(String key, PlaceSearchResponse value) {
    if (maxCacheEntries <= 0) return;
    _cache.remove(key);
    _cache[key] = value;
    while (_cache.length > maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
  }

  static String _normalizeCacheKey(String q) =>
      q.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

  static double? _parseDouble(Object? raw) {
    if (raw is num) {
      final v = raw.toDouble();
      return v.isFinite ? v : null;
    }
    if (raw is String) {
      final v = double.tryParse(raw.trim());
      return (v != null && v.isFinite) ? v : null;
    }
    return null;
  }

  static String _clean(Object? raw) {
    if (raw is! String) return '';
    return raw.trim().replaceAll(RegExp(r'\s+'), ' ');
  }

  static String _nestedClean(Object? map, String key) {
    if (map is! Map) return '';
    return _clean(map[key]);
  }

  static String _formatEngStreet(Object? street) {
    if (street is! Map) return '';
    final no = _clean(street['BuildingNoFrom']);
    final name = _clean(street['StreetName']);
    return [if (no.isNotEmpty) no, if (name.isNotEmpty) name].join(' ');
  }

  static String _formatChiStreet(Object? street) {
    if (street is! Map) return '';
    final name = _clean(street['StreetName']);
    final no = _clean(street['BuildingNoFrom']);
    if (name.isEmpty) return '';
    return no.isNotEmpty ? '$name$no號' : name;
  }
}

class _SourceOutcome {
  const _SourceOutcome({required this.succeeded, required this.items});
  final bool succeeded;
  final List<PlaceResult> items;
}
