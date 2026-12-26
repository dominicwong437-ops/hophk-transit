// Verified HK Tramways (117/117 TD GTFS TRAM:99xxx poles) and Sun Ferry (8/104
// directed GTFS FERRY routes) ETA code mappings (T20, audit 2026-12-26).
//
// Unmapped stop/route codes fail closed to Static Only (never guessed).

class TramStationMapping {
  const TramStationMapping(this.stationCode, this.direction);

  final String stationCode;
  final String direction; // 'eastbound' or 'westbound'
}

/// Exact mapping from TD GTFS `stop_code` (99xxx) to HK Tramways API `(stationCode, direction)`.
/// Aligned 1-to-1 against `api.hktramways.com/api/v1/tram-eta/{code}/{dir}` `route_stations`.
const Map<String, TramStationMapping> kTramStopCodeMap = {
  '99101': TramStationMapping('02W', 'westbound'),
  '99102': TramStationMapping('04W', 'westbound'),
  '99103': TramStationMapping('06W', 'westbound'),
  '99104': TramStationMapping('08W', 'westbound'),
  '99105': TramStationMapping('10W', 'westbound'),
  '99106': TramStationMapping('12W', 'westbound'),
  '99107': TramStationMapping('14W', 'westbound'),
  '99108': TramStationMapping('16W', 'westbound'),
  '99109': TramStationMapping('18W', 'westbound'),
  '99110': TramStationMapping('20W', 'westbound'),
  '99111': TramStationMapping('22W', 'westbound'),
  '99112': TramStationMapping('24W', 'westbound'),
  '99113': TramStationMapping('26W', 'westbound'),
  '99114': TramStationMapping('28W', 'westbound'),
  '99115': TramStationMapping('30W', 'westbound'),
  '99116': TramStationMapping('32W', 'westbound'),
  '99117': TramStationMapping('34W', 'westbound'),
  '99118': TramStationMapping('36W', 'westbound'),
  '99119': TramStationMapping('38W', 'westbound'),
  '99120': TramStationMapping('40W', 'westbound'),
  '99121': TramStationMapping('42W', 'westbound'),
  '99122': TramStationMapping('44W', 'westbound'),
  '99123': TramStationMapping('46W', 'westbound'),
  '99124': TramStationMapping('48W', 'westbound'),
  '99125': TramStationMapping('50W', 'westbound'),
  '99126': TramStationMapping('52W', 'westbound'),
  '99127': TramStationMapping('54W', 'westbound'),
  '99128': TramStationMapping('56W', 'westbound'),
  '99129': TramStationMapping('58W', 'westbound'),
  '99130': TramStationMapping('60W', 'westbound'),
  '99131': TramStationMapping('39E', 'eastbound'),
  '99132': TramStationMapping('62W', 'westbound'),
  '99133': TramStationMapping('64W', 'westbound'),
  '99134': TramStationMapping('66W', 'westbound'),
  '99135': TramStationMapping('68W', 'westbound'),
  '99136': TramStationMapping('70W', 'westbound'),
  '99137': TramStationMapping('72W', 'westbound'),
  '99138': TramStationMapping('74W', 'westbound'),
  '99139': TramStationMapping('76W', 'westbound'),
  '99140': TramStationMapping('WM', 'westbound'),
  '99141': TramStationMapping('78W', 'westbound'),
  '99142': TramStationMapping('80W', 'westbound'),
  '99143': TramStationMapping('82W', 'westbound'),
  '99144': TramStationMapping('84W', 'westbound'),
  '99145': TramStationMapping('86W', 'westbound'),
  '99146': TramStationMapping('88W', 'westbound'),
  '99147': TramStationMapping('90W', 'westbound'),
  '99148': TramStationMapping('92W', 'westbound'),
  '99149': TramStationMapping('96W', 'westbound'),
  '99150': TramStationMapping('98W', 'westbound'),
  '99151': TramStationMapping('100W', 'westbound'),
  '99152': TramStationMapping('102W', 'westbound'),
  '99153': TramStationMapping('104W', 'westbound'),
  '99201': TramStationMapping('KTT', 'eastbound'),
  '99202': TramStationMapping('01E', 'eastbound'),
  '99203': TramStationMapping('03E', 'eastbound'),
  '99204': TramStationMapping('05E', 'eastbound'),
  '99205': TramStationMapping('07E', 'eastbound'),
  '99206': TramStationMapping('09E', 'eastbound'),
  '99207': TramStationMapping('11E', 'eastbound'),
  '99208': TramStationMapping('13E', 'eastbound'),
  '99209': TramStationMapping('15E', 'eastbound'),
  '99210': TramStationMapping('17E', 'eastbound'),
  '99211': TramStationMapping('19E', 'eastbound'),
  '99212': TramStationMapping('WMT', 'eastbound'),
  '99213': TramStationMapping('21E', 'eastbound'),
  '99214': TramStationMapping('23E', 'eastbound'),
  '99215': TramStationMapping('25E', 'eastbound'),
  '99216': TramStationMapping('27E', 'eastbound'),
  '99217': TramStationMapping('29E', 'eastbound'),
  '99218': TramStationMapping('31E', 'eastbound'),
  '99219': TramStationMapping('33E', 'eastbound'),
  '99220': TramStationMapping('35E', 'eastbound'),
  '99221': TramStationMapping('37E', 'eastbound'),
  '99222': TramStationMapping('41E', 'eastbound'),
  '99223': TramStationMapping('43E', 'eastbound'),
  '99224': TramStationMapping('45E', 'eastbound'),
  '99225': TramStationMapping('CBT', 'westbound'),
  '99226': TramStationMapping('47E', 'eastbound'),
  '99227': TramStationMapping('49E', 'eastbound'),
  '99228': TramStationMapping('51E', 'eastbound'),
  '99230': TramStationMapping('53E', 'eastbound'),
  '99231': TramStationMapping('55E', 'eastbound'),
  '99232': TramStationMapping('57E', 'eastbound'),
  '99233': TramStationMapping('59E', 'eastbound'),
  '99234': TramStationMapping('61E', 'eastbound'),
  '99235': TramStationMapping('63E', 'eastbound'),
  '99236': TramStationMapping('65E', 'eastbound'),
  '99237': TramStationMapping('69E', 'eastbound'),
  '99238': TramStationMapping('71E', 'eastbound'),
  '99239': TramStationMapping('73E', 'eastbound'),
  '99240': TramStationMapping('75E', 'eastbound'),
  '99241': TramStationMapping('77E', 'eastbound'),
  '99242': TramStationMapping('79E', 'eastbound'),
  '99243': TramStationMapping('81E', 'eastbound'),
  '99244': TramStationMapping('83E', 'eastbound'),
  '99245': TramStationMapping('85E', 'eastbound'),
  '99246': TramStationMapping('87E', 'eastbound'),
  '99247': TramStationMapping('89E', 'eastbound'),
  '99248': TramStationMapping('91E', 'eastbound'),
  '99249': TramStationMapping('95E', 'eastbound'),
  '99250': TramStationMapping('99E', 'eastbound'),
  '99251': TramStationMapping('101E', 'eastbound'),
  '99252': TramStationMapping('93E', 'eastbound'),
  '99301': TramStationMapping('105', 'eastbound'),
  '99302': TramStationMapping('106', 'eastbound'),
  '99303': TramStationMapping('107', 'eastbound'),
  '99304': TramStationMapping('HVT', 'westbound'),
  '99305': TramStationMapping('110', 'westbound'),
  '99306': TramStationMapping('112', 'westbound'),
  '99307': TramStationMapping('108', 'eastbound'),
  '99308': TramStationMapping('109', 'westbound'),
  '99309': TramStationMapping('111', 'westbound'),
  '99310': TramStationMapping('SKT', 'westbound'),
  '99311': TramStationMapping('67E', 'eastbound'),
  '99312': TramStationMapping('NPT', 'westbound'),
  '99313': TramStationMapping('WST', 'eastbound'),
};

/// Verified DATA.GOV.HK Tier-A Sun Ferry ETA route codes (`sunferry-eta-eta`).
/// Key format: `'<routeCode>:<bound>'` (`bound` is 'O' or 'I').
/// Direction verified against TD GTFS `route_stop` seq=1 pier in live DB `20261226T131102Z`.
const Map<String, String> kSunFerryRouteCodeMap = {
  '7005:O': 'CECC', // Central Pier 5 -> Cheung Chau
  '7005:I': 'CCCE', // Cheung Chau -> Central Pier 5
  '7006:O': 'CEMW', // Central Pier 6 -> Mui Wo
  '7006:I': 'MWCE', // Mui Wo -> Central Pier 6
  '7019:O': 'NPHH', // North Point (West) -> Hung Hom (North)
  '7019:I': 'HHNP', // Hung Hom (North) -> North Point (West)
  '7020:O': 'NPKC', // North Point (West) -> Kowloon City
  '7020:I': 'KCNP', // Kowloon City -> North Point (West)
};

/// Verified DATA.GOV.HK Tier-A HKKF ETA route mapping (`hkkf-hkkfdata-hkkf-eta-data`).
/// Official spec: `HKKF_ETA_Data_Dictionary.pdf` v1.3 §2.4 (`/opendata/eta/{route_id}/{direction}`).
class HkkfRouteMapping {
  const HkkfRouteMapping({
    required this.routeId,
    required this.direction,
    required this.destinationEn,
    required this.destinationZh,
    this.allowedStopCodes,
  });

  final int routeId;
  final String direction; // 'outbound' or 'inbound'
  final String destinationEn;
  final String destinationZh;

  /// Optional pier allowlist (used on FERRY:7014 where HKKF route 4 covers only Peng Chau <-> Hei Ling Chau).
  final Set<String>? allowedStopCodes;
}

/// Verified DATA.GOV.HK Tier-A HKKF ETA routes (8 directed GTFS FERRY routes).
/// Direction verified against `HKKF_ETA_Data_Dictionary.pdf` v1.3 + live `/opendata/route/`
/// and TD GTFS `route_stop` piers in live DB `20261226T131102Z`.
const Map<String, HkkfRouteMapping> kHkkfRouteMap = {
  '7008:O': HkkfRouteMapping(
    routeId: 1,
    direction: 'outbound',
    destinationEn: 'Sok Kwu Wan',
    destinationZh: '索罟灣',
  ),
  '7008:I': HkkfRouteMapping(
    routeId: 1,
    direction: 'inbound',
    destinationEn: 'Central',
    destinationZh: '中環',
  ),
  '7009:O': HkkfRouteMapping(
    routeId: 2,
    direction: 'outbound',
    destinationEn: 'Yung Shue Wan',
    destinationZh: '榕樹灣',
  ),
  '7009:I': HkkfRouteMapping(
    routeId: 2,
    direction: 'inbound',
    destinationEn: 'Central',
    destinationZh: '中環',
  ),
  '7007:O': HkkfRouteMapping(
    routeId: 3,
    direction: 'outbound',
    destinationEn: 'Peng Chau',
    destinationZh: '坪洲',
  ),
  '7007:I': HkkfRouteMapping(
    routeId: 3,
    direction: 'inbound',
    destinationEn: 'Central',
    destinationZh: '中環',
  ),
  // FERRY:7014 is Central -> Peng Chau -> Hei Ling Chau in TD GTFS; HKKF route_id=4 is strictly Peng Chau <-> Hei Ling Chau.
  '7014:O': HkkfRouteMapping(
    routeId: 4,
    direction: 'outbound',
    destinationEn: 'Hei Ling Chau',
    destinationZh: '喜靈洲',
    allowedStopCodes: {'101109'},
  ),
  '7014:I': HkkfRouteMapping(
    routeId: 4,
    direction: 'inbound',
    destinationEn: 'Peng Chau',
    destinationZh: '坪洲',
    allowedStopCodes: {'101324'},
  ),
};

/// Lookup helper returning true when a FERRY route has a verified Sun Ferry live ETA code.
bool isSunFerryEtaSupported(String routeCode, String bound) {
  final key = '${routeCode.trim()}:${bound.trim().toUpperCase()}';
  return kSunFerryRouteCodeMap.containsKey(key);
}

/// Returns the verified HKKF mapping for `(routeCode, bound)` and optional `stopCode`.
HkkfRouteMapping? lookupHkkfMapping(
  String routeCode,
  String bound, {
  String? stopCode,
}) {
  final key = '${routeCode.trim()}:${bound.trim().toUpperCase()}';
  final m = kHkkfRouteMap[key];
  if (m == null) return null;
  if (stopCode != null && stopCode.trim().isNotEmpty && m.allowedStopCodes != null) {
    if (!m.allowedStopCodes!.contains(stopCode.trim())) return null;
  }
  return m;
}

/// Lookup helper returning true when a FERRY route (and optional pier) has a verified HKKF live ETA code.
bool isHkkfEtaSupported(String routeCode, String bound, {String? stopCode}) {
  return lookupHkkfMapping(routeCode, bound, stopCode: stopCode) != null;
}

/// Combined lookup for all Tier-A verified live-ETA ferry routes (Sun Ferry 8 + HKKF 8 = 16/104 directed).
bool isFerryEtaSupported(String routeCode, String bound, {String? stopCode}) {
  return isSunFerryEtaSupported(routeCode, bound) ||
      isHkkfEtaSupported(routeCode, bound, stopCode: stopCode);
}

/// Lookup helper returning true when a TRAM stop has a verified live ETA station code.
bool isTramEtaSupported(String stopCode) {
  return kTramStopCodeMap.containsKey(stopCode.trim());
}
