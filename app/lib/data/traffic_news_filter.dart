import '../disruptions/disruption_models.dart';

/// Descriptor for one of the 10 Hong Kong MTR Heavy Rail lines.
///
/// Strictly Heavy Rail only — NO High Speed Rail (高鐵), NO Intercity Through
/// Train (城際直通車), and NO Light Rail (輕鐵).
class MtrHeavyRailLine {
  const MtrHeavyRailLine({
    required this.code,
    required this.nameZh,
    required this.nameEn,
  });

  final String code;
  final String nameZh;
  final String nameEn;
}

/// Exact 10 MTR Heavy Rail lines displayed on the Traffic News page.
const List<MtrHeavyRailLine> kMtrHeavyRailLines = [
  MtrHeavyRailLine(code: 'ISL', nameZh: '港島綫', nameEn: 'Island Line'),
  MtrHeavyRailLine(code: 'TWL', nameZh: '荃灣綫', nameEn: 'Tsuen Wan Line'),
  MtrHeavyRailLine(code: 'KTL', nameZh: '觀塘綫', nameEn: 'Kwun Tong Line'),
  MtrHeavyRailLine(code: 'EAL', nameZh: '東鐵綫', nameEn: 'East Rail Line'),
  MtrHeavyRailLine(code: 'TML', nameZh: '屯馬綫', nameEn: 'Tuen Ma Line'),
  MtrHeavyRailLine(code: 'TKL', nameZh: '將軍澳綫', nameEn: 'Tseung Kwan O Line'),
  MtrHeavyRailLine(code: 'TCL', nameZh: '東涌綫', nameEn: 'Tung Chung Line'),
  MtrHeavyRailLine(code: 'AEL', nameZh: '機場快綫', nameEn: 'Airport Express'),
  MtrHeavyRailLine(code: 'SIL', nameZh: '南港島綫', nameEn: 'South Island Line'),
  MtrHeavyRailLine(code: 'DRL', nameZh: '迪士尼綫', nameEn: 'Disneyland Resort Line'),
];

const List<String> _excludedKeywordsLower = [
  // Traditional Chinese
  '高鐵',
  '廣深港',
  '高速鐵路',
  '西九龍高鐵',
  '內地',
  '大陸',
  '深圳',
  '廣州',
  '珠海',
  '拱北',
  '蓮塘',
  '皇崗',
  '福田',
  // Simplified Chinese
  '高铁',
  '广深港',
  '高速铁路',
  '西九龙高铁',
  '内地',
  '大陆',
  '广州',
  '莲塘',
  '皇岗',
  // English (matched case-insensitively)
  'high speed rail',
  'high-speed rail',
  'mainland',
];

final RegExp _xrlWordPattern = RegExp(r'\bxrl\b', caseSensitive: false);

/// Returns `true` when [text] references High Speed Rail / XRL or Mainland
/// cross-boundary services that must be excluded from Hong Kong local traffic
/// news (TC / SC / EN, case-insensitive).
bool isExcludedMainlandOrHsrNews(String text) {
  if (text.isEmpty) return false;
  final lower = text.toLowerCase();
  for (final kw in _excludedKeywordsLower) {
    if (lower.contains(kw)) return true;
  }
  return _xrlWordPattern.hasMatch(lower);
}

/// Filters a list of TD [TrafficIncident]s to retain only Hong Kong local news.
List<TrafficIncident> filterHkLocalIncidents(List<TrafficIncident> incidents) {
  return incidents.where((inc) {
    final combined = [
      inc.titleCn,
      inc.titleEn,
      inc.contentCn,
      inc.contentEn,
      inc.locationCn,
      inc.locationEn,
    ].join(' ');
    return !isExcludedMainlandOrHsrNews(combined);
  }).toList(growable: false);
}
