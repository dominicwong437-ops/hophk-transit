// Domain models for Tier-A Hong Kong government place/address search (T16).
// Places are represented strictly as VenueAnchors and NEVER merged into physical transit stop poles.

import '../routing/routing_models.dart';

class PlaceResult {
  const PlaceResult({
    required this.id,
    required this.nameEn,
    required this.nameZh,
    required this.addressEn,
    required this.addressZh,
    required this.districtEn,
    required this.districtZh,
    required this.lat,
    required this.lon,
    required this.sourceId,
    required this.sourceLabel,
    this.score,
  });

  final String id;
  final String nameEn;
  final String nameZh;
  final String addressEn;
  final String addressZh;
  final String districtEn;
  final String districtZh;
  final double lat;
  final double lon;
  final String sourceId;
  final String sourceLabel;
  final double? score;

  String get displayName {
    if (nameEn.isNotEmpty && nameZh.isNotEmpty && nameEn != nameZh) {
      return '$nameEn · $nameZh';
    }
    if (nameEn.isNotEmpty) return nameEn;
    if (nameZh.isNotEmpty) return nameZh;
    if (addressEn.isNotEmpty) return addressEn;
    return addressZh;
  }

  String get primaryNameEn =>
      nameEn.isNotEmpty ? nameEn : (addressEn.isNotEmpty ? addressEn : nameZh);

  String? get primaryNameZh =>
      nameZh.isNotEmpty ? nameZh : (addressZh.isNotEmpty ? addressZh : null);

  String get displaySubtitle {
    final parts = <String>[];
    final addr = addressEn.isNotEmpty ? addressEn : addressZh;
    if (addr.isNotEmpty && addr != nameEn && addr != nameZh) {
      parts.add(addr);
    }
    final dist = districtEn.isNotEmpty ? districtEn : districtZh;
    if (dist.isNotEmpty && !addr.toLowerCase().contains(dist.toLowerCase())) {
      parts.add(dist);
    }
    parts.add(sourceLabel);
    return parts.join(' · ');
  }

  /// Converts this place/address into a router [VenueAnchor] (never merged into stop poles).
  VenueAnchor toVenueAnchor(String role) {
    return VenueAnchor.centroid(
      id: 'place:$role:$id',
      nameEn: primaryNameEn,
      nameZh: primaryNameZh,
      lat: lat,
      lon: lon,
    );
  }
}

enum PlaceSearchStatus { ok, empty, tooShort, offlineOrError }

class PlaceSearchResponse {
  const PlaceSearchResponse({
    required this.status,
    this.results = const [],
    this.fromCache = false,
    this.attributionText = defaultAttributionText,
    this.errorMessage,
  });

  static const String defaultAttributionText =
      'Places: Lands Department (CSDI/GeoInfo Map) · Digital Policy Office (ALS / DATA.GOV.HK)';

  final PlaceSearchStatus status;
  final List<PlaceResult> results;
  final bool fromCache;
  final String attributionText;
  final String? errorMessage;
}
