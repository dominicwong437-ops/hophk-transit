import 'dart:math' as math;

/// Match quality tier ordered strictly from strongest to weakest:
/// `exact > aliasExact > prefix > substring > token > online`.
enum SearchMatchTier {
  exact,
  aliasExact,
  prefix,
  substring,
  token,
  online,
}

/// Pure-Dart search hit used for tiered ranking and local+online deduplication.
class SmartSearchHit {
  const SmartSearchHit({
    required this.id,
    required this.nameZh,
    required this.nameEn,
    this.subtitle = '',
    this.aliases = const [],
    this.isOnline = false,
    this.lat,
    this.lon,
    this.tier = SearchMatchTier.online,
    this.collapsedCount = 1,
    this.stopUid,
    this.routeUid,
  });

  final String id;
  final String nameZh;
  final String nameEn;
  final String subtitle;
  final List<String> aliases;
  final bool isOnline;
  final double? lat;
  final double? lon;
  final SearchMatchTier tier;
  final int collapsedCount;
  final String? stopUid;
  final String? routeUid;

  SmartSearchHit copyWith({
    SearchMatchTier? tier,
    int? collapsedCount,
  }) {
    return SmartSearchHit(
      id: id,
      nameZh: nameZh,
      nameEn: nameEn,
      subtitle: subtitle,
      aliases: aliases,
      isOnline: isOnline,
      lat: lat,
      lon: lon,
      tier: tier ?? this.tier,
      collapsedCount: collapsedCount ?? this.collapsedCount,
      stopUid: stopUid,
      routeUid: routeUid,
    );
  }
}

/// Pure-Dart denylist patterns blocking non-destination infrastructure noise
/// from place search suggestions (case-insensitive).
const List<String> kSearchNoiseKeywords = [
  'wi-fi',
  'wifi',
  'hotspot',
  '熱點',
  '热点',
  '公廁',
  '公共廁所',
  '廁所',
  '公厕',
  'public toilet',
  'toilet',
  '燈柱',
  '街燈',
  '灯柱',
  'lamp post',
  'lamppost',
  'street light',
  '消防栓',
  '消防喉',
  '消防龍頭',
  'fire hydrant',
  '電話亭',
  '电话亭',
  'telephone kiosk',
  'payphone',
  '自動心臟除顫器',
  '心臟除顫器',
  '心臟去顫器',
  '除顫器',
  '去顫器',
  'defibrillator',
  '垃圾收集站',
  '垃圾站',
  'refuse collection',
  'refuse station',
  '郵箱',
  '郵筒',
  'post box',
  'postbox',
  'letter box',
  '回收箱',
  '回收筒',
  'recycling bin',
  'waste separation',
];

final RegExp _aedWordPattern = RegExp(r'\baed\b', caseSensitive: false);

/// Explicit destination category classification for place search results
/// (UI-WIRE-1 Addendum 2).
enum PlaceDestinationCategory {
  housingEstate,
  building,
  school,
  hospital,
  mall,
  government,
  landmark,
  park,
  sportsCentre,
  library,
  market,
  station,
  generalAddress,
  excludedFacility,
}

/// Allowlisted destination categories permitted in place search results.
const Set<PlaceDestinationCategory> kAllowedDestinationCategories = {
  PlaceDestinationCategory.housingEstate,
  PlaceDestinationCategory.building,
  PlaceDestinationCategory.school,
  PlaceDestinationCategory.hospital,
  PlaceDestinationCategory.mall,
  PlaceDestinationCategory.government,
  PlaceDestinationCategory.landmark,
  PlaceDestinationCategory.park,
  PlaceDestinationCategory.sportsCentre,
  PlaceDestinationCategory.library,
  PlaceDestinationCategory.market,
  PlaceDestinationCategory.station,
  PlaceDestinationCategory.generalAddress,
};

/// Returns `true` when [text] matches a non-destination facility/equipment POI
/// (AED, Wi-Fi hotspot, public toilet, refuse station, post box, recycling bin,
/// lamp post, fire hydrant, payphone).
bool isNoiseSearchResult(String text) {
  if (text.isEmpty) return false;
  final lower = text.toLowerCase();
  if (_aedWordPattern.hasMatch(lower)) return true;
  for (final kw in kSearchNoiseKeywords) {
    if (lower.contains(kw)) return true;
  }
  return false;
}

/// Classifies a LandsD / ALS place entry into an explicit destination category.
/// Facility/equipment POIs (e.g. AEDs inside malls) are ALWAYS classified as
/// [PlaceDestinationCategory.excludedFacility].
PlaceDestinationCategory classifyPlaceDestination({
  required String nameZh,
  required String nameEn,
  String addressZh = '',
  String addressEn = '',
}) {
  final primary = '$nameZh $nameEn';
  final full = '$primary $addressZh $addressEn'.toLowerCase();
  // Check primary name first for facility/equipment POIs so "自動心臟除顫器 - InPARK"
  // is excluded even though "InPARK" looks like a mall/building.
  if (isNoiseSearchResult(primary) || isNoiseSearchResult('$addressZh $addressEn')) {
    return PlaceDestinationCategory.excludedFacility;
  }
  if (_matchesAny(full, const ['醫院', '診所', 'hospital', 'clinic'])) {
    return PlaceDestinationCategory.hospital;
  }
  if (_matchesAny(full, const ['圖書館', 'library'])) {
    return PlaceDestinationCategory.library;
  }
  if (_matchesAny(full, const ['街市', '市場', 'market'])) {
    return PlaceDestinationCategory.market;
  }
  if (_matchesAny(full, const ['體育館', '運動場', '游泳池', 'sports centre', 'sports center', 'stadium', 'swimming pool'])) {
    return PlaceDestinationCategory.sportsCentre;
  }
  if (_matchesAny(full, const ['公園', '花園', '郊野公園', '海濱長廊', 'park', 'garden', 'promenade'])) {
    return PlaceDestinationCategory.park;
  }
  if (_matchesAny(full, const ['商場', '購物中心', '廣場', 'mall', 'plaza', 'shopping centre', 'shopping center'])) {
    return PlaceDestinationCategory.mall;
  }
  if (_matchesAny(full, const ['大學', '學院', '中學', '小學', '學校', '幼稚園', 'university', 'college', 'school', 'kindergarten'])) {
    return PlaceDestinationCategory.school;
  }
  if (_matchesAny(full, const ['港鐵站', '地鐵站', '輕鐵站', '車站', '站', 'mtr station', 'station', 'pier', '碼頭'])) {
    return PlaceDestinationCategory.station;
  }
  if (_matchesAny(full, const ['邨', '苑', '屋苑', 'estate', 'gardens', 'court'])) {
    return PlaceDestinationCategory.housingEstate;
  }
  if (_matchesAny(full, const ['政府', '合署', '市政大廈', '警署', '法院', '郵政局', 'government', 'municipal', 'police', 'law court', 'post office'])) {
    return PlaceDestinationCategory.government;
  }
  if (_matchesAny(full, const ['大廈', '大樓', '中心', '閣', '樓', '座', 'building', 'tower', 'centre', 'center', 'house', 'mansion'])) {
    return PlaceDestinationCategory.building;
  }
  return PlaceDestinationCategory.generalAddress;
}

bool _matchesAny(String lowerText, List<String> terms) {
  for (final t in terms) {
    if (lowerText.contains(t)) return true;
  }
  return false;
}

/// Returns `true` strictly when the place classifies into an allowlisted
/// destination category (excludes AEDs and other equipment/facility POIs).
bool isAllowedPlaceDestination({
  required String nameZh,
  required String nameEn,
  String addressZh = '',
  String addressEn = '',
}) {
  final category = classifyPlaceDestination(
    nameZh: nameZh,
    nameEn: nameEn,
    addressZh: addressZh,
    addressEn: addressEn,
  );
  return kAllowedDestinationCategories.contains(category);
}

final RegExp _blockPhasePattern = RegExp(
  r'\s*(?:block|blk|tower|phase|stage)\s*[a-z0-9]+$|\s*第?\s*[0-9一二三四五六七八九十]+\s*(?:座|期)$',
  caseSensitive: false,
);

/// Normalizes a place/stop name for deduplication by lowercasing, trimming
/// whitespace, and stripping trailing block/phase suffixes.
String normalizeBlockPhaseSuffix(String raw) {
  var s = raw.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  s = s.replaceAll(_blockPhasePattern, '').trim();
  return s;
}

/// Evaluates the strictest [SearchMatchTier] for [hit] against [query].
/// Returns `null` when a local hit does not match [query] at all.
SearchMatchTier? classifySearchMatchTier(SmartSearchHit hit, String query) {
  if (hit.isOnline) return SearchMatchTier.online;

  final q = query.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  if (q.isEmpty) return SearchMatchTier.token;

  final zh = hit.nameZh.trim().toLowerCase();
  final en = hit.nameEn.trim().toLowerCase();
  final normAliases =
      hit.aliases.map((a) => a.trim().toLowerCase()).where((a) => a.isNotEmpty);

  if (zh == q || en == q) return SearchMatchTier.exact;
  for (final a in normAliases) {
    if (a == q) return SearchMatchTier.aliasExact;
  }
  if (zh.startsWith(q) || en.startsWith(q)) return SearchMatchTier.prefix;
  for (final a in normAliases) {
    if (a.startsWith(q)) return SearchMatchTier.prefix;
  }
  if (zh.contains(q) || en.contains(q)) return SearchMatchTier.substring;
  for (final a in normAliases) {
    if (a.contains(q)) return SearchMatchTier.substring;
  }

  final tokens = q.split(' ').where((t) => t.isNotEmpty).toList();
  if (tokens.length > 1) {
    final haystack = [zh, en, ...normAliases].join(' ');
    if (tokens.every(haystack.contains)) {
      return SearchMatchTier.token;
    }
  }
  return null;
}

/// Ranks [candidates] strictly by `exact > aliasExact > prefix > substring >
/// token > online`, supports multi-word token matching, filters noise results,
/// and collapses duplicates across local and online hits (tracking `collapsedCount`).
List<SmartSearchHit> rankAndCollapseSmartSearchHits({
  required String query,
  required List<SmartSearchHit> candidates,
}) {
  final scored = <SmartSearchHit>[];
  for (final c in candidates) {
    final combinedText = '${c.nameZh} ${c.nameEn} ${c.subtitle}';
    if (isNoiseSearchResult(combinedText)) continue;
    final tier = classifySearchMatchTier(c, query);
    if (tier == null) continue;
    scored.add(c.copyWith(tier: tier, collapsedCount: 1));
  }

  scored.sort((a, b) {
    final tierCmp = a.tier.index.compareTo(b.tier.index);
    if (tierCmp != 0) return tierCmp;
    final localCmp = (a.isOnline ? 1 : 0).compareTo(b.isOnline ? 1 : 0);
    if (localCmp != 0) return localCmp;
    final aLen = a.nameZh.isNotEmpty ? a.nameZh.length : a.nameEn.length;
    final bLen = b.nameZh.isNotEmpty ? b.nameZh.length : b.nameEn.length;
    return aLen.compareTo(bLen);
  });

  final byKey = <String, SmartSearchHit>{};
  for (final item in scored) {
    final baseName = item.nameZh.isNotEmpty ? item.nameZh : item.nameEn;
    final key = normalizeBlockPhaseSuffix(baseName);
    final existing = byKey[key];
    if (existing == null) {
      byKey[key] = item;
    } else {
      byKey[key] = existing.copyWith(
        collapsedCount: existing.collapsedCount + 1,
      );
    }
  }
  return byKey.values.toList(growable: false);
}

/// Returns `false` when online geocoding should be short-circuited because
/// local hits already provide a strong exact, alias-exact, or prefix match.
bool shouldQueryOnline(String query, List<SmartSearchHit> localHits) {
  final trimmed = query.trim();
  if (trimmed.length < 2) return false;
  for (final hit in localHits) {
    if (hit.isOnline) continue;
    final tier = classifySearchMatchTier(hit, trimmed);
    if (tier == SearchMatchTier.exact ||
        tier == SearchMatchTier.aliasExact ||
        tier == SearchMatchTier.prefix) {
      return false;
    }
  }
  return true;
}

final List<RegExp> _verboseTerminusSuffixes = [
  RegExp(r'\s*公共運輸交匯處$'),
  RegExp(r'\s*巴士總站$'),
  RegExp(r'\s*總站$'),
  RegExp(r'\s*Public Transport Interchange$', caseSensitive: false),
  RegExp(r'\s*Bus Terminus$', caseSensitive: false),
];

/// Unambiguous 1-to-1 place/direction display simplifications sourced directly
/// from `pipeline/data/bbi-direction-alias-seed.json` (`destination_aliases`).
/// Display-only: never used for IDs, deduplication, or routing.
const Map<String, String> kDirectionAliasSimplifications = {
  '灣仔 (香港會議展覽中心)': '灣仔(會展)',
  '灣仔會議展覽中心': '灣仔(會展)',
  '尖沙咀 (九龍站)': '九龍站',
  '尖沙咀（九龍站）': '九龍站',
  '中環 (渡輪碼頭)': '中環碼頭',
  '中環(渡輪碼頭)': '中環碼頭',
  '將軍澳 (康盛花園)': '康盛花園',
  '將軍澳康盛花園': '康盛花園',
  '銅鑼灣 (禮頓中心)': '銅鑼灣禮頓中心',
  '銅鑼灣 (天后站)': '銅鑼灣(天后)',
  '金鐘站 (東)': '金鐘(東)',
  '屯門（菁田及和田）': '屯門(菁田邨)',
  '中環 (交易廣場)': '中環(交易廣場)',
  '中環 (機利民街)': '中環(機利文街)',
  '中環 (永和街)': '中環(永和街)',
  '中環 (港澳碼頭)': '中環(港澳碼頭)',
  '中環 (香港站)': '中環(香港站)',
  '北角 (健康中街)': '北角(健康中街)',
  '北角 (百福道)': '北角(百福道)',
  '啟德 (協調道)': '啟德(協調道)',
  '太古 (康怡廣場)': '太古(康怡廣場)',
  '小西灣 (藍灣半島)': '小西灣(藍灣半島)',
  '慈雲山 (南)': '慈雲山(南)',
  '東涌 (北)': '東涌(北)',
  '柴灣 (東)': '柴灣(東)',
  '華富 (中)': '華富(中)',
  '跑馬地 (下)': '跑馬地(下)',
  '金鐘站 (西)': '金鐘站(西)',
  '銅鑼灣 (摩頓台)': '銅鑼灣(摩頓台)',
  '銅鑼灣 (東院道)': '銅鑼灣(東院道)',
};

/// Display-only simplifier for verbose terminus suffixes, pipe-delimited
/// ferry strings, and unambiguous `bbi-direction-alias-seed.json` aliases.
/// NEVER use the returned string for IDs, deduplication, or routing.
String simplifyTransitDisplayName(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return s;

  // Collapse pipe- or slash-duplicated names (e.g.
  // "屯門站公共運輸交匯處 / 港鐵屯門站小巴") to ONE concise display name.
  if (s.contains('|') || s.contains(' / ')) {
    final parts = s
        .split(RegExp(r'\s*(?:\||/)\s*'))
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList();
    if (parts.isNotEmpty) {
      s = parts.first;
    }
  }

  for (final re in _verboseTerminusSuffixes) {
    final shortened = s.replaceFirst(re, '').trim();
    if (shortened.isNotEmpty) {
      s = shortened;
    }
  }

  final alias = kDirectionAliasSimplifications[s];
  if (alias != null) {
    s = alias;
  }
  return s;
}

/// Formats a straight-line distance in meters as `140m` or `1.2 km`.
String formatDistanceHint(double meters) {
  if (!meters.isFinite || meters < 0) return '';
  if (meters < 1000) return '${meters.round()}m';
  return '${(meters / 1000.0).toStringAsFixed(1)} km';
}

/// Approximate Haversine distance in meters between two WGS84 coordinates.
double haversineDistanceMeters(
  double lat1,
  double lon1,
  double lat2,
  double lon2,
) {
  const earthRadiusM = 6371000.0;
  final dLat = (lat2 - lat1) * math.pi / 180.0;
  final dLon = (lon2 - lon1) * math.pi / 180.0;
  final rLat1 = lat1 * math.pi / 180.0;
  final rLat2 = lat2 * math.pi / 180.0;
  final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(rLat1) *
          math.cos(rLat2) *
          math.sin(dLon / 2) *
          math.sin(dLon / 2);
  return 2 * earthRadiusM * math.asin(math.min(1.0, math.sqrt(a)));
}
