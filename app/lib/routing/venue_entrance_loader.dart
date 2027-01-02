// Multi-entrance venue loader for isolated OpenStreetMap (ODbL 1.0) snapshots (Issue #18).
//
// Guardrails:
// - v4-LKG safe: checks `sqlite_master` for optional `venue_entrance` table.
// - Never mutates physical transit stops; only expands PlaceResult VenueAnchors.

import 'dart:math' as math;

import 'package:sqflite/sqflite.dart';

import 'routing_models.dart';

const String kOsmVenueEntranceAttribution =
    '© OpenStreetMap contributors (ODbL 1.0)';

class VenueRecord {
  const VenueRecord({
    required this.venueKey,
    required this.nameZh,
    required this.nameEn,
    required this.category,
    required this.entrances,
  });

  final String venueKey;
  final String nameZh;
  final String nameEn;
  final String category;
  final List<EntrancePoint> entrances;

  double get centroidLat {
    if (entrances.isEmpty) return 0;
    return entrances.map((e) => e.lat).reduce((a, b) => a + b) /
        entrances.length;
  }

  double get centroidLon {
    if (entrances.isEmpty) return 0;
    return entrances.map((e) => e.lon).reduce((a, b) => a + b) /
        entrances.length;
  }
}

double _venueHaversineM(double lat1, double lon1, double lat2, double lon2) {
  const r = 6371000.0;
  final dLat = (lat2 - lat1) * math.pi / 180.0;
  final dLon = (lon2 - lon1) * math.pi / 180.0;
  final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(lat1 * math.pi / 180.0) *
          math.cos(lat2 * math.pi / 180.0) *
          math.sin(dLon / 2) *
          math.sin(dLon / 2);
  return r * 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
}

String _normVenueName(String s) {
  return s
      .toLowerCase()
      .replaceAll(RegExp(r'[\s\(\)\[\]（）\-·,，.。/]+'), '')
      .trim();
}

/// Loads multi-entrance venues from the optional additive `venue_entrance` table.
Future<List<VenueRecord>> loadVenueEntrancesSafely(Database db) async {
  final tbl = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type='table' AND name='venue_entrance' LIMIT 1",
  );
  if (tbl.isEmpty) return const [];

  final rows = await db.rawQuery(
    'SELECT venue_key, name_zh, name_en, category, entrance_id, label_zh, lat, lon '
    'FROM venue_entrance ORDER BY venue_key, entrance_id',
  );
  final byKey = <String, List<Map<String, Object?>>>{};
  for (final r in rows) {
    final key = (r['venue_key'] ?? '').toString().trim();
    if (key.isEmpty) continue;
    byKey.putIfAbsent(key, () => []).add(r);
  }
  final out = <VenueRecord>[];
  for (final entry in byKey.entries) {
    final first = entry.value.first;
    final nameZh = (first['name_zh'] ?? '').toString().trim();
    final nameEn = (first['name_en'] ?? '').toString().trim();
    final category = (first['category'] ?? '').toString().trim();
    final entrances = <EntrancePoint>[];
    for (final r in entry.value) {
      final entId = (r['entrance_id'] ?? '').toString().trim();
      final lat = (r['lat'] as num?)?.toDouble();
      final lon = (r['lon'] as num?)?.toDouble();
      if (entId.isEmpty || lat == null || lon == null) continue;
      final labelZh = r['label_zh']?.toString().trim();
      entrances.add(
        EntrancePoint(
          id: entId,
          lat: lat,
          lon: lon,
          labelZh: (labelZh != null && labelZh.isNotEmpty) ? labelZh : nameZh,
          labelEn: nameEn.isNotEmpty ? nameEn : null,
        ),
      );
    }
    if (entrances.length >= 2) {
      out.add(
        VenueRecord(
          venueKey: entry.key,
          nameZh: nameZh,
          nameEn: nameEn,
          category: category,
          entrances: List<EntrancePoint>.unmodifiable(entrances),
        ),
      );
    }
  }
  return out;
}

/// Attempts to expand a place (by name + coordinates) into a multi-entrance
/// [VenueAnchor] from [venues]. Returns `null` if no venue matches.
VenueAnchor? matchVenueAnchor({
  required String role,
  required String placeId,
  required String nameZh,
  required String nameEn,
  required double lat,
  required double lon,
  required List<VenueRecord> venues,
  double maxDistanceMeters = 800.0,
}) {
  if (venues.isEmpty) return null;
  final normZh = _normVenueName(nameZh);
  final normEn = _normVenueName(nameEn);

  VenueRecord? best;
  var bestScore = double.infinity;
  for (final v in venues) {
    final vZh = _normVenueName(v.nameZh);
    final vEn = _normVenueName(v.nameEn);
    final zhMatch = normZh.isNotEmpty &&
        vZh.isNotEmpty &&
        (normZh == vZh || normZh.contains(vZh) || vZh.contains(normZh));
    final enMatch = normEn.length >= 4 &&
        vEn.length >= 4 &&
        (normEn == vEn || normEn.contains(vEn) || vEn.contains(normEn));
    if (!zhMatch && !enMatch) continue;

    // Require the place coordinate to be reasonably close to at least one entrance
    // or the venue centroid so homonyms in other districts never false-match.
    var minDist = _venueHaversineM(lat, lon, v.centroidLat, v.centroidLon);
    for (final e in v.entrances) {
      final d = _venueHaversineM(lat, lon, e.lat, e.lon);
      if (d < minDist) minDist = d;
    }
    if (minDist > maxDistanceMeters) continue;
    if (minDist < bestScore) {
      bestScore = minDist;
      best = v;
    }
  }

  if (best == null) return null;
  return VenueAnchor(
    id: 'place:$role:$placeId',
    nameEn: nameEn.isNotEmpty ? nameEn : best.nameEn,
    nameZh: nameZh.isNotEmpty ? nameZh : best.nameZh,
    entrances: [
      for (final e in best.entrances)
        EntrancePoint(
          id: 'place:$role:$placeId:${e.id}',
          lat: e.lat,
          lon: e.lon,
          labelEn: e.labelEn,
          labelZh: e.labelZh,
          slopeFactor: e.slopeFactor,
          hardSlope: e.hardSlope,
        ),
    ],
    isCentroidFallback: false,
  );
}
