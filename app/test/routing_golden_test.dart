// T13 offline pure-Dart journey router tests:
// - 19 golden HK corridor sanity, mode, no-backtracking, excluded-agency, and dominance tests
// - Perf budget report on the 19-query golden set
// - Focused unit tests for WalkModel, schedule/holiday/first_last/headway, adult-only fare/BBI,
//   multi-entrance VenueAnchor, and SqliteRoutingLoader against bundled seed DB.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/routing/sqlite_routing_loader.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

RoutingGraph _buildGoldenHkGraph() {
  final stops = <RoutingStop>[
    // Hong Kong Island
    const RoutingStop(stopUid: 'MTR:KET', operatorCode: 'MTR', mode: 'mtr', stopCode: 'KET', nameZh: '堅尼地城', nameEn: 'Kennedy Town', lat: 22.2814, lon: 114.1288),
    const RoutingStop(stopUid: 'MTR:HKU', operatorCode: 'MTR', mode: 'mtr', stopCode: 'HKU', nameZh: '香港大學', nameEn: 'HKU', lat: 22.2839, lon: 114.1356),
    const RoutingStop(stopUid: 'MTR:CEN', operatorCode: 'MTR', mode: 'mtr', stopCode: 'CEN', nameZh: '中環', nameEn: 'Central', lat: 22.2819, lon: 114.1583),
    const RoutingStop(stopUid: 'AEL:HOK', operatorCode: 'AEL', mode: 'ael', stopCode: 'HOK', nameZh: '香港', nameEn: 'Hong Kong', lat: 22.2848, lon: 114.1581),
    const RoutingStop(stopUid: 'MTR:ADM', operatorCode: 'MTR', mode: 'mtr', stopCode: 'ADM', nameZh: '金鐘', nameEn: 'Admiralty', lat: 22.2790, lon: 114.1646),
    const RoutingStop(stopUid: 'MTR:WAC', operatorCode: 'MTR', mode: 'mtr', stopCode: 'WAC', nameZh: '灣仔', nameEn: 'Wan Chai', lat: 22.2777, lon: 114.1731),
    const RoutingStop(stopUid: 'MTR:CAB', operatorCode: 'MTR', mode: 'mtr', stopCode: 'CAB', nameZh: '銅鑼灣', nameEn: 'Causeway Bay', lat: 22.2804, lon: 114.1850),
    const RoutingStop(stopUid: 'MTR:CHW', operatorCode: 'MTR', mode: 'mtr', stopCode: 'CHW', nameZh: '柴灣', nameEn: 'Chai Wan', lat: 22.2647, lon: 114.2367),
    const RoutingStop(stopUid: 'MTR:OCP', operatorCode: 'MTR', mode: 'mtr', stopCode: 'OCP', nameZh: '海洋公園', nameEn: 'Ocean Park', lat: 22.2487, lon: 114.1749),
    const RoutingStop(stopUid: 'MTR:EXC', operatorCode: 'MTR', mode: 'mtr', stopCode: 'EXC', nameZh: '會展', nameEn: 'Exhibition Centre', lat: 22.2812, lon: 114.1753),

    // Tram (same-name unmerged poles, static-only)
    const RoutingStop(stopUid: 'TRAM:KET', operatorCode: 'TRAM', mode: 'tram', stopCode: '01W', nameZh: '堅尼地城', nameEn: 'Kennedy Town', lat: 22.2816, lon: 114.1290),
    const RoutingStop(stopUid: 'TRAM:CEN', operatorCode: 'TRAM', mode: 'tram', stopCode: '30W', nameZh: '中環', nameEn: 'Central', lat: 22.2813, lon: 114.1586),
    const RoutingStop(stopUid: 'TRAM:CAB', operatorCode: 'TRAM', mode: 'tram', stopCode: '50W', nameZh: '銅鑼灣', nameEn: 'Causeway Bay', lat: 22.2801, lon: 114.1846),
    const RoutingStop(stopUid: 'TRAM:CHW', operatorCode: 'TRAM', mode: 'tram', stopCode: '99E', nameZh: '柴灣', nameEn: 'Chai Wan', lat: 22.2650, lon: 114.2363),

    // Aberdeen & Island buses
    const RoutingStop(stopUid: 'CTB:ABD', operatorCode: 'CTB', mode: 'bus', stopCode: 'ABD1', nameZh: '香港仔', nameEn: 'Aberdeen', lat: 22.2479, lon: 114.1544),
    const RoutingStop(stopUid: 'CTB:CAB', operatorCode: 'CTB', mode: 'bus', stopCode: 'CAB1', nameZh: '銅鑼灣', nameEn: 'Causeway Bay', lat: 22.2802, lon: 114.1849),

    // Ferry piers (Tier-A + excluded DB trap)
    const RoutingStop(stopUid: 'FERRY:CEN4', operatorCode: 'FERRY', mode: 'ferry', stopCode: 'CEN4', nameZh: '中環碼頭', nameEn: 'Central Pier', lat: 22.2870, lon: 114.1582),
    const RoutingStop(stopUid: 'FERRY:MWO', operatorCode: 'FERRY', mode: 'ferry', stopCode: 'MWO', nameZh: '梅窩碼頭', nameEn: 'Mui Wo Pier', lat: 22.2647, lon: 114.0019),
    const RoutingStop(stopUid: 'FERRY:CCH', operatorCode: 'FERRY', mode: 'ferry', stopCode: 'CCH', nameZh: '長洲碼頭', nameEn: 'Cheung Chau Pier', lat: 22.2089, lon: 114.0282),
    const RoutingStop(stopUid: 'FERRY:TST', operatorCode: 'FERRY', mode: 'ferry', stopCode: 'TST', nameZh: '尖沙咀碼頭', nameEn: 'Tsim Sha Tsui Pier', lat: 22.2939, lon: 114.1686),
    const RoutingStop(stopUid: 'DB:DBY', operatorCode: 'DB', mode: 'ferry', stopCode: 'DBY', nameZh: '愉景灣', nameEn: 'Discovery Bay', lat: 22.2954, lon: 114.0170),
    const RoutingStop(stopUid: 'DB:CEN3', operatorCode: 'DB', mode: 'ferry', stopCode: 'CEN3', nameZh: '中環3號碼頭', nameEn: 'Central Pier 3', lat: 22.2869, lon: 114.1580),

    // Kowloon & Tseung Kwan O
    const RoutingStop(stopUid: 'MTR:TST', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TST', nameZh: '尖沙咀', nameEn: 'Tsim Sha Tsui', lat: 22.2975, lon: 114.1722),
    const RoutingStop(stopUid: 'MTR:ETS', operatorCode: 'MTR', mode: 'mtr', stopCode: 'ETS', nameZh: '尖東', nameEn: 'East Tsim Sha Tsui', lat: 22.2956, lon: 114.1753),
    const RoutingStop(stopUid: 'MTR:MOK', operatorCode: 'MTR', mode: 'mtr', stopCode: 'MOK', nameZh: '旺角', nameEn: 'Mong Kok', lat: 22.3193, lon: 114.1694),
    const RoutingStop(stopUid: 'MTR:HUH', operatorCode: 'MTR', mode: 'mtr', stopCode: 'HUH', nameZh: '紅磡', nameEn: 'Hung Hom', lat: 22.3030, lon: 114.1816),
    const RoutingStop(stopUid: 'MTR:DIH', operatorCode: 'MTR', mode: 'mtr', stopCode: 'DIH', nameZh: '鑽石山', nameEn: 'Diamond Hill', lat: 22.3400, lon: 114.2017),
    const RoutingStop(stopUid: 'MTR:WTS', operatorCode: 'MTR', mode: 'mtr', stopCode: 'WTS', nameZh: '黃大仙', nameEn: 'Wong Tai Sin', lat: 22.3418, lon: 114.1938),
    const RoutingStop(stopUid: 'MTR:KWT', operatorCode: 'MTR', mode: 'mtr', stopCode: 'KWT', nameZh: '觀塘', nameEn: 'Kwun Tong', lat: 22.3122, lon: 114.2264),
    const RoutingStop(stopUid: 'MTR:TKO', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TKO', nameZh: '將軍澳', nameEn: 'Tseung Kwan O', lat: 22.3075, lon: 114.2600),
    const RoutingStop(stopUid: 'MTR:MEF', operatorCode: 'MTR', mode: 'mtr', stopCode: 'MEF', nameZh: '美孚', nameEn: 'Mei Foo', lat: 22.3372, lon: 114.1376),
    const RoutingStop(stopUid: 'MTR:KOW', operatorCode: 'MTR', mode: 'mtr', stopCode: 'KOW', nameZh: '九龍', nameEn: 'Kowloon', lat: 22.3049, lon: 114.1615),
    const RoutingStop(stopUid: 'AEL:KOW', operatorCode: 'AEL', mode: 'ael', stopCode: 'KOW', nameZh: '九龍', nameEn: 'Kowloon', lat: 22.3050, lon: 114.1616),
    const RoutingStop(stopUid: 'MTR:NAC', operatorCode: 'MTR', mode: 'mtr', stopCode: 'NAC', nameZh: '南昌', nameEn: 'Nam Cheong', lat: 22.3267, lon: 114.1534),

    // New Territories & Lantau
    const RoutingStop(stopUid: 'MTR:TSW', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TSW', nameZh: '荃灣', nameEn: 'Tsuen Wan', lat: 22.3736, lon: 114.1178),
    const RoutingStop(stopUid: 'MTR:TWW', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TWW', nameZh: '荃灣西', nameEn: 'Tsuen Wan West', lat: 22.3687, lon: 114.1097),
    const RoutingStop(stopUid: 'MTR:TSY', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TSY', nameZh: '青衣', nameEn: 'Tsing Yi', lat: 22.3584, lon: 114.1071),
    const RoutingStop(stopUid: 'AEL:TSY', operatorCode: 'AEL', mode: 'ael', stopCode: 'TSY', nameZh: '青衣', nameEn: 'Tsing Yi', lat: 22.3585, lon: 114.1072),
    const RoutingStop(stopUid: 'MTR:SUN', operatorCode: 'MTR', mode: 'mtr', stopCode: 'SUN', nameZh: '欣澳', nameEn: 'Sunny Bay', lat: 22.3319, lon: 114.0289),
    const RoutingStop(stopUid: 'MTR:DIS', operatorCode: 'MTR', mode: 'mtr', stopCode: 'DIS', nameZh: '迪士尼', nameEn: 'Disneyland Resort', lat: 22.3156, lon: 114.0450),
    const RoutingStop(stopUid: 'MTR:TUC', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TUC', nameZh: '東涌', nameEn: 'Tung Chung', lat: 22.2892, lon: 113.9410),
    const RoutingStop(stopUid: 'AEL:AIR', operatorCode: 'AEL', mode: 'ael', stopCode: 'AIR', nameZh: '機場', nameEn: 'Airport', lat: 22.3160, lon: 113.9369),
    const RoutingStop(stopUid: 'MTR:SHS', operatorCode: 'MTR', mode: 'mtr', stopCode: 'SHS', nameZh: '上水', nameEn: 'Sheung Shui', lat: 22.5011, lon: 114.1281),
    const RoutingStop(stopUid: 'MTR:FAN', operatorCode: 'MTR', mode: 'mtr', stopCode: 'FAN', nameZh: '粉嶺', nameEn: 'Fanling', lat: 22.4922, lon: 114.1387),
    const RoutingStop(stopUid: 'MTR:TAP', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TAP', nameZh: '大埔墟', nameEn: 'Tai Po Market', lat: 22.4446, lon: 114.1704),
    const RoutingStop(stopUid: 'MTR:UNI', operatorCode: 'MTR', mode: 'mtr', stopCode: 'UNI', nameZh: '大學', nameEn: 'University', lat: 22.4133, lon: 114.2102),
    const RoutingStop(stopUid: 'MTR:SHT', operatorCode: 'MTR', mode: 'mtr', stopCode: 'SHT', nameZh: '沙田', nameEn: 'Sha Tin', lat: 22.3827, lon: 114.1873),
    const RoutingStop(stopUid: 'MTR:MOS', operatorCode: 'MTR', mode: 'mtr', stopCode: 'MOS', nameZh: '馬鞍山', nameEn: 'Ma On Shan', lat: 22.4249, lon: 114.2314),
    const RoutingStop(stopUid: 'MTR:YUL', operatorCode: 'MTR', mode: 'mtr', stopCode: 'YUL', nameZh: '元朗', nameEn: 'Yuen Long', lat: 22.4461, lon: 114.0352),
    const RoutingStop(stopUid: 'MTR:TUM', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TUM', nameZh: '屯門', nameEn: 'Tuen Mun', lat: 22.3951, lon: 113.9731),

    // LRT, KMB, LWB, NLB
    const RoutingStop(stopUid: 'LRT:YUL', operatorCode: 'LRT', mode: 'lrt', stopCode: '600', nameZh: '元朗', nameEn: 'Yuen Long', lat: 22.4450, lon: 114.0347),
    const RoutingStop(stopUid: 'LRT:TUM', operatorCode: 'LRT', mode: 'lrt', stopCode: '295', nameZh: '屯門', nameEn: 'Tuen Mun', lat: 22.3949, lon: 113.9730),
    const RoutingStop(stopUid: 'KMB:TMT', operatorCode: 'KMB', mode: 'bus', stopCode: 'TMT1', nameZh: '大美督', nameEn: 'Tai Mei Tuk', lat: 22.4706, lon: 114.2339),
    const RoutingStop(stopUid: 'KMB:TAP', operatorCode: 'KMB', mode: 'bus', stopCode: 'TAP1', nameZh: '大埔墟站', nameEn: 'Tai Po Market Station', lat: 22.4445, lon: 114.1702),
    const RoutingStop(stopUid: 'KMB:SHT', operatorCode: 'KMB', mode: 'bus', stopCode: 'SHT1', nameZh: '沙田', nameEn: 'Sha Tin', lat: 22.3825, lon: 114.1870),
    const RoutingStop(stopUid: 'KMB:TSW', operatorCode: 'KMB', mode: 'bus', stopCode: 'TSW1', nameZh: '荃灣', nameEn: 'Tsuen Wan', lat: 22.3733, lon: 114.1175),
    const RoutingStop(stopUid: 'KMB:KOW', operatorCode: 'KMB', mode: 'bus', stopCode: 'KOW1', nameZh: '九龍站', nameEn: 'Kowloon Station', lat: 22.3048, lon: 114.1613),
    const RoutingStop(stopUid: 'LWB:TUM', operatorCode: 'LWB', mode: 'bus', stopCode: 'LTUM', nameZh: '屯門', nameEn: 'Tuen Mun', lat: 22.3952, lon: 113.9733),
    const RoutingStop(stopUid: 'LWB:AIR', operatorCode: 'LWB', mode: 'bus', stopCode: 'LAIR', nameZh: '機場', nameEn: 'Airport', lat: 22.3161, lon: 113.9370),
    const RoutingStop(stopUid: 'NLB:TAO', operatorCode: 'NLB', mode: 'bus', stopCode: 'TAO1', nameZh: '大澳', nameEn: 'Tai O', lat: 22.2547, lon: 113.8617),
    const RoutingStop(stopUid: 'NLB:TUC', operatorCode: 'NLB', mode: 'bus', stopCode: 'TUC1', nameZh: '東涌', nameEn: 'Tung Chung', lat: 22.2891, lon: 113.9412),

    // Overpriced cross-harbour bus trap for #19 Tsuen Wan -> Elements
    const RoutingStop(stopUid: 'KMB+CTB:TSW', operatorCode: 'KMB+CTB', mode: 'bus', stopCode: 'XH1', nameZh: '荃灣', nameEn: 'Tsuen Wan', lat: 22.3735, lon: 114.1177),
    const RoutingStop(stopUid: 'KMB+CTB:KOW', operatorCode: 'KMB+CTB', mode: 'bus', stopCode: 'XH2', nameZh: '西隧口', nameEn: 'Western Harbour Crossing', lat: 22.3046, lon: 114.1612),
    // Backtracking trap stop far south of Tsuen Wan -> Elements
    const RoutingStop(stopUid: 'KMB:BACKTRACK', operatorCode: 'KMB', mode: 'bus', stopCode: 'BT1', nameZh: '柴灣角', nameEn: 'Backtrack North', lat: 22.4600, lon: 114.1178),
  ];

  final routes = <RoutingRoute>[
    // MTR lines
    const RoutingRoute(routeUid: 'MTR:ISL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'ISL', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'MTR:ISL:I:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'ISL', bound: 'I', svcType: '1'),
    const RoutingRoute(routeUid: 'MTR:TWL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'TWL', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'MTR:TWL:I:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'TWL', bound: 'I', svcType: '1'),
    const RoutingRoute(routeUid: 'MTR:EAL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'EAL', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'MTR:EAL:I:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'EAL', bound: 'I', svcType: '1'),
    const RoutingRoute(routeUid: 'MTR:KTL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'KTL', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'MTR:TML:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'TML', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'MTR:TCL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'TCL', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'MTR:TCL:I:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'TCL', bound: 'I', svcType: '1'),
    const RoutingRoute(routeUid: 'MTR:TKL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'TKL', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'MTR:SIL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'SIL', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'MTR:DRL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'DRL', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'AEL:AEL:O:1', operatorCode: 'AEL', mode: 'ael', routeCode: 'AEL', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'LRT:610:O:1', operatorCode: 'LRT', mode: 'lrt', routeCode: '610', bound: 'O', svcType: '1'),

    // Tram & Ferries (+ excluded DB trap)
    const RoutingRoute(routeUid: 'TRAM:E:O:1', operatorCode: 'TRAM', mode: 'tram', routeCode: 'E', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'FERRY:MWO:O:1', operatorCode: 'FERRY', mode: 'ferry', routeCode: 'CEN-MWO', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'FERRY:CCH:O:1', operatorCode: 'FERRY', mode: 'ferry', routeCode: 'CEN-CCH', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'FERRY:SF:O:1', operatorCode: 'FERRY', mode: 'ferry', routeCode: 'CEN-TST', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'DB:DBY:O:1', operatorCode: 'DB', mode: 'ferry', routeCode: 'DBY-CEN', bound: 'O', svcType: '1'),

    // Buses
    const RoutingRoute(routeUid: 'KMB:75K:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '75K', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'KMB:49X:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '49X', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'KMB:30X:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '30X', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'CTB:72:O:1', operatorCode: 'CTB', mode: 'bus', routeCode: '72', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'CTB:15C:O:1', operatorCode: 'CTB', mode: 'bus', routeCode: '15C', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'LWB:A33X:O:1', operatorCode: 'LWB', mode: 'bus', routeCode: 'A33X', bound: 'O', svcType: '1'),
    const RoutingRoute(routeUid: 'NLB:11:O:1', operatorCode: 'NLB', mode: 'bus', routeCode: '11', bound: 'O', svcType: '1'),

    // Overpriced cross-harbour bus trap for #19 Tsuen Wan -> Elements (and #18 same-side trap)
    const RoutingRoute(
      routeUid: 'KMB+CTB:930X:O:1',
      operatorCode: 'KMB+CTB',
      mode: 'bus',
      routeCode: '930X',
      bound: 'O',
      svcType: '1',
      isJointOp: true,
      avgSpeedMpsOverride: 10.0,
    ),
    // Backtracking route north before turning south
    const RoutingRoute(routeUid: 'KMB:BT:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '99B', bound: 'O', svcType: '1'),
  ];

  final routeStops = <RoutingRouteStop>[
    // ISL: KET -> HKU -> CEN -> ADM -> WAC -> CAB -> CHW
    const RoutingRouteStop(routeUid: 'MTR:ISL:O:1', seq: 1, stopUid: 'MTR:KET'),
    const RoutingRouteStop(routeUid: 'MTR:ISL:O:1', seq: 2, stopUid: 'MTR:HKU'),
    const RoutingRouteStop(routeUid: 'MTR:ISL:O:1', seq: 3, stopUid: 'MTR:CEN'),
    const RoutingRouteStop(routeUid: 'MTR:ISL:O:1', seq: 4, stopUid: 'MTR:ADM'),
    const RoutingRouteStop(routeUid: 'MTR:ISL:O:1', seq: 5, stopUid: 'MTR:WAC'),
    const RoutingRouteStop(routeUid: 'MTR:ISL:O:1', seq: 6, stopUid: 'MTR:CAB'),
    const RoutingRouteStop(routeUid: 'MTR:ISL:O:1', seq: 7, stopUid: 'MTR:CHW'),

    // ISL inbound: ADM -> CEN -> HKU -> KET
    const RoutingRouteStop(routeUid: 'MTR:ISL:I:1', seq: 1, stopUid: 'MTR:ADM'),
    const RoutingRouteStop(routeUid: 'MTR:ISL:I:1', seq: 2, stopUid: 'MTR:CEN'),
    const RoutingRouteStop(routeUid: 'MTR:ISL:I:1', seq: 3, stopUid: 'MTR:HKU'),
    const RoutingRouteStop(routeUid: 'MTR:ISL:I:1', seq: 4, stopUid: 'MTR:KET'),

    // TWL outbound CEN -> ADM -> TST -> MOK -> MEF -> TSW
    const RoutingRouteStop(routeUid: 'MTR:TWL:O:1', seq: 1, stopUid: 'MTR:CEN'),
    const RoutingRouteStop(routeUid: 'MTR:TWL:O:1', seq: 2, stopUid: 'MTR:ADM'),
    const RoutingRouteStop(routeUid: 'MTR:TWL:O:1', seq: 3, stopUid: 'MTR:TST'),
    const RoutingRouteStop(routeUid: 'MTR:TWL:O:1', seq: 4, stopUid: 'MTR:MOK'),
    const RoutingRouteStop(routeUid: 'MTR:TWL:O:1', seq: 5, stopUid: 'MTR:MEF'),
    const RoutingRouteStop(routeUid: 'MTR:TWL:O:1', seq: 6, stopUid: 'MTR:TSW'),

    // TWL inbound TSW -> MEF -> MOK -> TST -> ADM -> CEN
    const RoutingRouteStop(routeUid: 'MTR:TWL:I:1', seq: 1, stopUid: 'MTR:TSW'),
    const RoutingRouteStop(routeUid: 'MTR:TWL:I:1', seq: 2, stopUid: 'MTR:MEF'),
    const RoutingRouteStop(routeUid: 'MTR:TWL:I:1', seq: 3, stopUid: 'MTR:MOK'),
    const RoutingRouteStop(routeUid: 'MTR:TWL:I:1', seq: 4, stopUid: 'MTR:TST'),
    const RoutingRouteStop(routeUid: 'MTR:TWL:I:1', seq: 5, stopUid: 'MTR:ADM'),
    const RoutingRouteStop(routeUid: 'MTR:TWL:I:1', seq: 6, stopUid: 'MTR:CEN'),

    // EAL: SHS -> FAN -> TAP -> UNI -> SHT -> HUH -> EXC -> ADM
    const RoutingRouteStop(routeUid: 'MTR:EAL:O:1', seq: 1, stopUid: 'MTR:SHS'),
    const RoutingRouteStop(routeUid: 'MTR:EAL:O:1', seq: 2, stopUid: 'MTR:FAN'),
    const RoutingRouteStop(routeUid: 'MTR:EAL:O:1', seq: 3, stopUid: 'MTR:TAP'),
    const RoutingRouteStop(routeUid: 'MTR:EAL:O:1', seq: 4, stopUid: 'MTR:UNI'),
    const RoutingRouteStop(routeUid: 'MTR:EAL:O:1', seq: 5, stopUid: 'MTR:SHT'),
    const RoutingRouteStop(routeUid: 'MTR:EAL:O:1', seq: 6, stopUid: 'MTR:HUH'),
    const RoutingRouteStop(routeUid: 'MTR:EAL:O:1', seq: 7, stopUid: 'MTR:EXC'),
    const RoutingRouteStop(routeUid: 'MTR:EAL:O:1', seq: 8, stopUid: 'MTR:ADM'),

    // EAL reverse: ADM -> ... -> UNI
    const RoutingRouteStop(routeUid: 'MTR:EAL:I:1', seq: 1, stopUid: 'MTR:ADM'),
    const RoutingRouteStop(routeUid: 'MTR:EAL:I:1', seq: 2, stopUid: 'MTR:EXC'),
    const RoutingRouteStop(routeUid: 'MTR:EAL:I:1', seq: 3, stopUid: 'MTR:HUH'),
    const RoutingRouteStop(routeUid: 'MTR:EAL:I:1', seq: 4, stopUid: 'MTR:SHT'),
    const RoutingRouteStop(routeUid: 'MTR:EAL:I:1', seq: 5, stopUid: 'MTR:UNI'),

    // KTL: KWT -> DIH -> WTS -> MOK
    const RoutingRouteStop(routeUid: 'MTR:KTL:O:1', seq: 1, stopUid: 'MTR:KWT'),
    const RoutingRouteStop(routeUid: 'MTR:KTL:O:1', seq: 2, stopUid: 'MTR:DIH'),
    const RoutingRouteStop(routeUid: 'MTR:KTL:O:1', seq: 3, stopUid: 'MTR:WTS'),
    const RoutingRouteStop(routeUid: 'MTR:KTL:O:1', seq: 4, stopUid: 'MTR:MOK'),

    // TML: MOS -> DIH -> HUH -> ETS -> NAC -> MEF -> TWW -> YUL -> TUM
    const RoutingRouteStop(routeUid: 'MTR:TML:O:1', seq: 1, stopUid: 'MTR:MOS'),
    const RoutingRouteStop(routeUid: 'MTR:TML:O:1', seq: 2, stopUid: 'MTR:DIH'),
    const RoutingRouteStop(routeUid: 'MTR:TML:O:1', seq: 3, stopUid: 'MTR:HUH'),
    const RoutingRouteStop(routeUid: 'MTR:TML:O:1', seq: 4, stopUid: 'MTR:ETS'),
    const RoutingRouteStop(routeUid: 'MTR:TML:O:1', seq: 5, stopUid: 'MTR:NAC'),
    const RoutingRouteStop(routeUid: 'MTR:TML:O:1', seq: 6, stopUid: 'MTR:MEF'),
    const RoutingRouteStop(routeUid: 'MTR:TML:O:1', seq: 7, stopUid: 'MTR:TWW'),
    const RoutingRouteStop(routeUid: 'MTR:TML:O:1', seq: 8, stopUid: 'MTR:YUL'),
    const RoutingRouteStop(routeUid: 'MTR:TML:O:1', seq: 9, stopUid: 'MTR:TUM'),

    // TCL outbound HOK -> KOW -> NAC -> TSY -> SUN -> TUC
    const RoutingRouteStop(routeUid: 'MTR:TCL:O:1', seq: 1, stopUid: 'AEL:HOK'),
    const RoutingRouteStop(routeUid: 'MTR:TCL:O:1', seq: 2, stopUid: 'MTR:KOW'),
    const RoutingRouteStop(routeUid: 'MTR:TCL:O:1', seq: 3, stopUid: 'MTR:NAC'),
    const RoutingRouteStop(routeUid: 'MTR:TCL:O:1', seq: 4, stopUid: 'MTR:TSY'),
    const RoutingRouteStop(routeUid: 'MTR:TCL:O:1', seq: 5, stopUid: 'MTR:SUN'),
    const RoutingRouteStop(routeUid: 'MTR:TCL:O:1', seq: 6, stopUid: 'MTR:TUC'),

    // TCL inbound NAC -> KOW
    const RoutingRouteStop(routeUid: 'MTR:TCL:I:1', seq: 1, stopUid: 'MTR:NAC'),
    const RoutingRouteStop(routeUid: 'MTR:TCL:I:1', seq: 2, stopUid: 'MTR:KOW'),

    // TKL: TKO -> WAC (via QUB/North Point abstraction in fixture)
    const RoutingRouteStop(routeUid: 'MTR:TKL:O:1', seq: 1, stopUid: 'MTR:TKO'),
    const RoutingRouteStop(routeUid: 'MTR:TKL:O:1', seq: 2, stopUid: 'MTR:WAC'),

    // SIL: ADM -> OCP
    const RoutingRouteStop(routeUid: 'MTR:SIL:O:1', seq: 1, stopUid: 'MTR:ADM'),
    const RoutingRouteStop(routeUid: 'MTR:SIL:O:1', seq: 2, stopUid: 'MTR:OCP'),

    // DRL: SUN -> DIS
    const RoutingRouteStop(routeUid: 'MTR:DRL:O:1', seq: 1, stopUid: 'MTR:SUN'),
    const RoutingRouteStop(routeUid: 'MTR:DRL:O:1', seq: 2, stopUid: 'MTR:DIS'),

    // AEL: HOK -> KOW -> TSY -> AIR
    const RoutingRouteStop(routeUid: 'AEL:AEL:O:1', seq: 1, stopUid: 'AEL:HOK'),
    const RoutingRouteStop(routeUid: 'AEL:AEL:O:1', seq: 2, stopUid: 'AEL:KOW'),
    const RoutingRouteStop(routeUid: 'AEL:AEL:O:1', seq: 3, stopUid: 'AEL:TSY'),
    const RoutingRouteStop(routeUid: 'AEL:AEL:O:1', seq: 4, stopUid: 'AEL:AIR'),

    // LRT: YUL -> TUM
    const RoutingRouteStop(routeUid: 'LRT:610:O:1', seq: 1, stopUid: 'LRT:YUL'),
    const RoutingRouteStop(routeUid: 'LRT:610:O:1', seq: 2, stopUid: 'LRT:TUM'),

    // Tram: KET -> CEN -> CAB -> CHW
    const RoutingRouteStop(routeUid: 'TRAM:E:O:1', seq: 1, stopUid: 'TRAM:KET'),
    const RoutingRouteStop(routeUid: 'TRAM:E:O:1', seq: 2, stopUid: 'TRAM:CEN'),
    const RoutingRouteStop(routeUid: 'TRAM:E:O:1', seq: 3, stopUid: 'TRAM:CAB'),
    const RoutingRouteStop(routeUid: 'TRAM:E:O:1', seq: 4, stopUid: 'TRAM:CHW'),

    // Ferries (+ excluded DB ferry)
    const RoutingRouteStop(routeUid: 'FERRY:MWO:O:1', seq: 1, stopUid: 'FERRY:MWO'),
    const RoutingRouteStop(routeUid: 'FERRY:MWO:O:1', seq: 2, stopUid: 'FERRY:CEN4'),
    const RoutingRouteStop(routeUid: 'FERRY:CCH:O:1', seq: 1, stopUid: 'FERRY:CCH'),
    const RoutingRouteStop(routeUid: 'FERRY:CCH:O:1', seq: 2, stopUid: 'FERRY:CEN4'),
    const RoutingRouteStop(routeUid: 'FERRY:SF:O:1', seq: 1, stopUid: 'FERRY:CEN4'),
    const RoutingRouteStop(routeUid: 'FERRY:SF:O:1', seq: 2, stopUid: 'FERRY:TST'),
    const RoutingRouteStop(routeUid: 'DB:DBY:O:1', seq: 1, stopUid: 'DB:DBY'),
    const RoutingRouteStop(routeUid: 'DB:DBY:O:1', seq: 2, stopUid: 'DB:CEN3'),

    // Buses
    const RoutingRouteStop(routeUid: 'KMB:75K:O:1', seq: 1, stopUid: 'KMB:TMT'),
    const RoutingRouteStop(routeUid: 'KMB:75K:O:1', seq: 2, stopUid: 'KMB:TAP'),
    const RoutingRouteStop(routeUid: 'KMB:49X:O:1', seq: 1, stopUid: 'KMB:SHT'),
    const RoutingRouteStop(routeUid: 'KMB:49X:O:1', seq: 2, stopUid: 'KMB:TSW'),
    const RoutingRouteStop(routeUid: 'KMB:30X:O:1', seq: 1, stopUid: 'KMB:TSW'),
    const RoutingRouteStop(routeUid: 'KMB:30X:O:1', seq: 2, stopUid: 'KMB:KOW'),
    const RoutingRouteStop(routeUid: 'CTB:72:O:1', seq: 1, stopUid: 'CTB:ABD'),
    const RoutingRouteStop(routeUid: 'CTB:72:O:1', seq: 2, stopUid: 'CTB:CAB'),
    const RoutingRouteStop(routeUid: 'CTB:15C:O:1', seq: 1, stopUid: 'FERRY:CEN4'),
    const RoutingRouteStop(routeUid: 'CTB:15C:O:1', seq: 2, stopUid: 'MTR:CEN'),
    const RoutingRouteStop(routeUid: 'LWB:A33X:O:1', seq: 1, stopUid: 'LWB:TUM'),
    const RoutingRouteStop(routeUid: 'LWB:A33X:O:1', seq: 2, stopUid: 'LWB:AIR'),
    const RoutingRouteStop(routeUid: 'NLB:11:O:1', seq: 1, stopUid: 'NLB:TAO'),
    const RoutingRouteStop(routeUid: 'NLB:11:O:1', seq: 2, stopUid: 'NLB:TUC'),

    // Overpriced cross-harbour bus trap for #19 Tsuen Wan -> Elements
    const RoutingRouteStop(routeUid: 'KMB+CTB:930X:O:1', seq: 1, stopUid: 'KMB+CTB:TSW'),
    const RoutingRouteStop(routeUid: 'KMB+CTB:930X:O:1', seq: 2, stopUid: 'KMB+CTB:KOW'),

    // Backtracking trap
    const RoutingRouteStop(routeUid: 'KMB:BT:O:1', seq: 1, stopUid: 'KMB:TSW'),
    const RoutingRouteStop(routeUid: 'KMB:BT:O:1', seq: 2, stopUid: 'KMB:BACKTRACK'),
    const RoutingRouteStop(routeUid: 'KMB:BT:O:1', seq: 3, stopUid: 'KMB:KOW'),
  ];

  final fareStages = <RoutingFareStage>[
    const RoutingFareStage(routeUid: 'TRAM:E:O:1', fromSeq: 1, toSeq: 4, dayType: 'ALL', fareFullCents: 330),
    const RoutingFareStage(routeUid: 'MTR:ISL:O:1', fromSeq: 1, toSeq: 7, dayType: 'ALL', fareFullCents: 1060),
    const RoutingFareStage(routeUid: 'MTR:ISL:I:1', fromSeq: 1, toSeq: 4, dayType: 'ALL', fareFullCents: 1060),
    const RoutingFareStage(routeUid: 'MTR:TWL:O:1', fromSeq: 1, toSeq: 6, dayType: 'ALL', fareFullCents: 1200),
    const RoutingFareStage(routeUid: 'MTR:TWL:I:1', fromSeq: 1, toSeq: 6, dayType: 'ALL', fareFullCents: 1200),
    const RoutingFareStage(routeUid: 'MTR:EAL:O:1', fromSeq: 1, toSeq: 8, dayType: 'ALL', fareFullCents: 2150),
    const RoutingFareStage(routeUid: 'MTR:EAL:I:1', fromSeq: 1, toSeq: 5, dayType: 'ALL', fareFullCents: 1950),
    const RoutingFareStage(routeUid: 'MTR:KTL:O:1', fromSeq: 1, toSeq: 4, dayType: 'ALL', fareFullCents: 650),
    const RoutingFareStage(routeUid: 'MTR:TML:O:1', fromSeq: 1, toSeq: 9, dayType: 'ALL', fareFullCents: 1200),
    const RoutingFareStage(routeUid: 'MTR:TCL:O:1', fromSeq: 1, toSeq: 6, dayType: 'ALL', fareFullCents: 2250),
    const RoutingFareStage(routeUid: 'MTR:TCL:I:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 550),
    const RoutingFareStage(routeUid: 'MTR:TKL:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1450),
    const RoutingFareStage(routeUid: 'MTR:SIL:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 620),
    const RoutingFareStage(routeUid: 'MTR:DRL:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 750),
    const RoutingFareStage(routeUid: 'AEL:AEL:O:1', fromSeq: 1, toSeq: 4, dayType: 'ALL', fareFullCents: 11000),
    const RoutingFareStage(routeUid: 'LRT:610:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 760),
    const RoutingFareStage(routeUid: 'FERRY:MWO:O:1', fromSeq: 1, toSeq: 2, dayType: 'WK', fareFullCents: 1720),
    const RoutingFareStage(routeUid: 'FERRY:MWO:O:1', fromSeq: 1, toSeq: 2, dayType: 'PH', fareFullCents: 2530),
    const RoutingFareStage(routeUid: 'FERRY:CCH:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1480),
    const RoutingFareStage(routeUid: 'FERRY:SF:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 500),
    const RoutingFareStage(routeUid: 'KMB:75K:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 610),
    const RoutingFareStage(routeUid: 'KMB:49X:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 940),
    const RoutingFareStage(routeUid: 'KMB:30X:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 980),
    const RoutingFareStage(routeUid: 'CTB:72:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 660),
    const RoutingFareStage(routeUid: 'CTB:15C:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 440),
    const RoutingFareStage(routeUid: 'LWB:A33X:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 2800),
    const RoutingFareStage(routeUid: 'NLB:11:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1360),
    // Overpriced cross-harbour bus fare (HK$25.80 vs KMB 30X HK$9.80!)
    const RoutingFareStage(routeUid: 'KMB+CTB:930X:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 2580),
    const RoutingFareStage(routeUid: 'KMB:BT:O:1', fromSeq: 1, toSeq: 3, dayType: 'ALL', fareFullCents: 900),
  ];

  final frequencies = <RoutingFrequency>[
    for (final r in routes)
      RoutingFrequency(
        routeUid: r.routeUid,
        serviceId: 'ALL',
        startTime: '06:00:00',
        endTime: '23:59:00',
        headwaySec: r.mode == 'mtr' ? 180 : (r.mode == 'ferry' ? 2400 : 600),
      ),
  ];

  final firstLast = <RoutingFirstLast>[
    for (final r in routes)
      RoutingFirstLast(
        routeUid: r.routeUid,
        dayType: 'ALL',
        firstTime: '05:30:00',
        lastTime: '25:00:00',
      ),
  ];

  final calendars = <RoutingServiceCalendar>[
    for (final r in routes)
      RoutingServiceCalendar(
        routeUid: r.routeUid,
        serviceId: 'ALL',
        mon: true,
        tue: true,
        wed: true,
        thu: true,
        fri: true,
        sat: true,
        sun: true,
        ph: true,
        startDate: '20260101',
        endDate: '20261231',
      ),
  ];

  return RoutingGraph(
    stops: stops,
    routes: routes,
    routeStops: routeStops,
    fareStages: fareStages,
    frequencies: frequencies,
    firstLast: firstLast,
    calendars: calendars,
  );
}

VenueAnchor _pt(String id, String name, double lat, double lon) =>
    VenueAnchor.centroid(id: id, nameEn: name, lat: lat, lon: lon);

void main() {
  test('19 golden HK queries satisfy sanity, mode, exclusion, dominance, and perf budget', () {
    final graph = _buildGoldenHkGraph();
    expect(graph.excludedRouteCount, 1); // DB ferry dropped strictly on load.
    expect(graph.excludedStopCount, 2);

    final router = JourneyRouter(graph);
    final dt = DateTime(2026, 12, 28, 9, 0); // Monday 09:00

    final queries = <(int, String, VenueAnchor, VenueAnchor, void Function(RoutingResult))>[
      (1, 'Central -> TST', _pt('o1', 'Central', 22.2819, 114.1583), _pt('d1', 'TST', 22.2975, 114.1722), (r) {
        expect(r.itineraries, isNotEmpty);
        final best = r.itineraries.first;
        expect(best.transitLegs.any((l) => l.operatorCode == 'MTR' || l.operatorCode == 'FERRY'), isTrue);
      }),
      (2, 'HKU -> CUHK', _pt('o2', 'HKU', 22.2839, 114.1356), _pt('d2', 'CUHK', 22.4133, 114.2102), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.first.transitLegs.every((l) => l.operatorCode == 'MTR'), isTrue);
      }),
      (3, 'Tuen Mun -> Airport', _pt('o3', 'Tuen Mun', 22.3951, 113.9731), _pt('d3', 'Airport', 22.3160, 113.9369), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.any((it) => it.transitLegs.any((l) => l.operatorCode == 'LWB')), isTrue);
      }),
      (4, 'Tai Mei Tuk -> Tai Po Market', _pt('o4', 'Tai Mei Tuk', 22.4706, 114.2339), _pt('d4', 'Tai Po Market', 22.4446, 114.1704), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.first.transitLegs.first.routeCode, '75K');
      }),
      (5, 'Sheung Shui -> Central', _pt('o5', 'Sheung Shui', 22.5011, 114.1281), _pt('d5', 'Central', 22.2819, 114.1583), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.first.transfers, lessThanOrEqualTo(1));
      }),
      (6, 'Tseung Kwan O -> Wan Chai', _pt('o6', 'TKO', 22.3075, 114.2600), _pt('d6', 'Wan Chai', 22.2777, 114.1731), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.first.transitLegs.first.routeCode, 'TKL');
      }),
      (7, 'Mui Wo -> Central (Tier-A ferry, DB excluded)', _pt('o7', 'Mui Wo', 22.2647, 114.0019), _pt('d7', 'Central', 22.2870, 114.1582), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.first.transitLegs.first.operatorCode, 'FERRY');
        expect(r.itineraries.every((it) => it.transitLegs.every((l) => l.operatorCode != 'DB')), isTrue);
      }),
      (8, 'Cheung Chau -> Mong Kok', _pt('o8', 'Cheung Chau', 22.2089, 114.0282), _pt('d8', 'Mong Kok', 22.3193, 114.1694), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.first.transitLegs.first.operatorCode, 'FERRY');
        expect(r.itineraries.first.transitLegs.any((l) => l.operatorCode == 'MTR'), isTrue);
      }),
      (9, 'Yuen Long -> Tuen Mun (LRT)', _pt('o9', 'Yuen Long', 22.4450, 114.0347), _pt('d9', 'Tuen Mun', 22.3949, 113.9730), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.any((it) => it.transitLegs.any((l) => l.operatorCode == 'LRT')), isTrue);
      }),
      (10, 'Kennedy Town -> Chai Wan (MTR + TRAM Pareto)', _pt('o10', 'Kennedy Town', 22.2814, 114.1288), _pt('d10', 'Chai Wan', 22.2647, 114.2367), (r) {
        expect(r.itineraries.any((it) => it.transitLegs.any((l) => l.operatorCode == 'MTR')), isTrue);
        expect(r.itineraries.any((it) => it.transitLegs.any((l) => l.operatorCode == 'TRAM')), isTrue);
      }),
      (11, 'Sha Tin -> Tsuen Wan', _pt('o11', 'Sha Tin', 22.3827, 114.1873), _pt('d11', 'Tsuen Wan', 22.3736, 114.1178), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.first.transitLegs.any((l) => l.routeCode == '49X'), isTrue);
      }),
      (12, 'Kwun Tong -> Airport', _pt('o12', 'Kwun Tong', 22.3122, 114.2264), _pt('d12', 'Airport', 22.3160, 113.9369), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.any((it) => it.transitLegs.any((l) => l.operatorCode == 'AEL')), isTrue);
      }),
      (13, 'Tai O -> Tung Chung', _pt('o13', 'Tai O', 22.2547, 113.8617), _pt('d13', 'Tung Chung', 22.2891, 113.9412), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.first.transitLegs.first.operatorCode, 'NLB');
      }),
      (14, 'Ma On Shan -> Hung Hom', _pt('o14', 'Ma On Shan', 22.4249, 114.2314), _pt('d14', 'Hung Hom', 22.3030, 114.1816), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.first.transitLegs.first.routeCode, 'TML');
        expect(r.itineraries.first.transfers, 0);
      }),
      (15, 'Wong Tai Sin -> Ocean Park', _pt('o15', 'Wong Tai Sin', 22.3418, 114.1938), _pt('d15', 'Ocean Park', 22.2487, 114.1749), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.first.transitLegs.any((l) => l.routeCode == 'SIL'), isTrue);
      }),
      (16, 'Tsing Yi -> Disneyland', _pt('o16', 'Tsing Yi', 22.3584, 114.1071), _pt('d16', 'Disneyland', 22.3156, 114.0450), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.first.transitLegs.any((l) => l.routeCode == 'DRL'), isTrue);
      }),
      (17, 'Fanling -> HKU', _pt('o17', 'Fanling', 22.4922, 114.1387), _pt('d17', 'HKU', 22.2839, 114.1356), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.first.transitLegs.first.routeCode, 'EAL');
        expect(
          r.itineraries.first.walkLegs.any((w) => w.isMtrInterchange && w.durationSec >= 240),
          isTrue,
        );
      }),
      (18, 'Aberdeen -> Causeway Bay', _pt('o18', 'Aberdeen', 22.2479, 114.1544), _pt('d18', 'Causeway Bay', 22.2802, 114.1849), (r) {
        expect(r.itineraries, isNotEmpty);
        expect(r.itineraries.every((it) => !it.hasPremiumRoute), isTrue);
      }),
      (19, 'Tsuen Wan -> Elements (no overpriced cross-harbour bus)', _pt('o19', 'Tsuen Wan', 22.3736, 114.1178), _pt('d19', 'Elements', 22.3049, 114.1615), (r) {
        expect(r.itineraries, isNotEmpty);
        // Must NOT pick overpriced cross-harbour 930X (HK$25.80) or backtracking 99B!
        for (final it in r.itineraries) {
          expect(it.transitLegs.every((l) => l.routeCode != '930X'), isTrue);
          expect(it.transitLegs.every((l) => l.routeCode != '99B'), isTrue);
        }
        expect(r.stats.prunedDominance, greaterThan(0));
      }),
    ];

    // Warm up Dart JIT across both direct (#1) and multi-leg transfer (#2) code paths.
    router.plan(RoutingQuery(origin: queries[0].$3, destination: queries[0].$4, departureTime: dt));
    router.plan(RoutingQuery(origin: queries[1].$3, destination: queries[1].$4, departureTime: dt));

    final elapsedMs = <double>[];
    String slowestLabel = '';
    double slowestMs = -1.0;
    RoutingStats? slowestStats;
    for (final (num, label, orig, dest, check) in queries) {
      final res = router.plan(RoutingQuery(origin: orig, destination: dest, departureTime: dt));
      final ms = res.stats.elapsedMicros / 1000.0;
      elapsedMs.add(ms);
      if (ms > slowestMs) {
        slowestMs = ms;
        slowestLabel = '#$num $label';
        slowestStats = res.stats;
      }
      expect(res.itineraries.length, lessThanOrEqualTo(10), reason: '#$num $label exceeded top-10 cap');
      for (final it in res.itineraries) {
        expect(it.timeLabel, TimeLabel.estimated);
        expect(it.transitLegs.length, lessThanOrEqualTo(4), reason: '#$num $label exceeded maxLegs=4');
        expect(it.transitLegs.every((l) => !excludedAgencies.contains(l.operatorCode)), isTrue);
      }
      check(res);
    }

    elapsedMs.sort();
    final mean = elapsedMs.reduce((a, b) => a + b) / elapsedMs.length;
    final p95 = elapsedMs[(elapsedMs.length * 0.95).floor().clamp(0, elapsedMs.length - 1)];
    final maxMs = elapsedMs.last;
    // ignore: avoid_print
    print('[T13 perf] 19 golden HK queries (warm): mean=${mean.toStringAsFixed(2)}ms p95=${p95.toStringAsFixed(2)}ms max=${maxMs.toStringAsFixed(2)}ms ($slowestLabel exp=${slowestStats?.expandedStates} cand=${slowestStats?.candidatesBeforePareto} bt=${slowestStats?.prunedBacktrack} dom=${slowestStats?.prunedDominance})');
    expect(mean, lessThan(25.0));
    expect(maxMs, lessThan(150.0));
  });

  test('WalkModel: detour, slope, bad weather, direction-aware cache, stop_group min 60s, MTR pairs', () {
    const urbanCfg = RoutingConfig(badWeather: false, slopeFactor: 1.0, walkSpeedMps: 1.2);
    final wm = WalkModel(urbanCfg);

    final urban = wm.estimate(fromId: 'A', fromLat: 22.28, fromLon: 114.15, toId: 'B', toLat: 22.281, toLon: 114.151, isUrban: true);
    final flat = wm.estimate(fromId: 'A', fromLat: 22.28, fromLon: 114.15, toId: 'B', toLat: 22.281, toLon: 114.151, isUrban: false);
    expect(urban.effectiveMeters, greaterThan(flat.effectiveMeters));
    expect(urban.distanceSource, WalkDistanceSource.estimated);

    // Direction-aware cache: A->B and B->A are distinct misses.
    wm.clearCache();
    wm.estimate(fromId: 'A', fromLat: 22.28, fromLon: 114.15, toId: 'B', toLat: 22.281, toLon: 114.151, slopeFactor: 1.0);
    wm.estimate(fromId: 'A', fromLat: 22.28, fromLon: 114.15, toId: 'B', toLat: 22.281, toLon: 114.151, slopeFactor: 1.0);
    wm.estimate(fromId: 'B', fromLat: 22.281, fromLon: 114.151, toId: 'A', toLat: 22.28, toLon: 114.15, slopeFactor: 1.25);
    expect(wm.cacheHits, 1);
    expect(wm.cacheMisses, 2);

    // Bad weather toggle increases walk duration.
    final badWm = WalkModel(const RoutingConfig(badWeather: true, badWeatherWalkFactor: 1.5));
    final wet = badWm.estimate(fromId: 'A', fromLat: 22.28, fromLon: 114.15, toId: 'B', toLat: 22.281, toLon: 114.151);
    expect(wet.badWeatherApplied, isTrue);
    expect(wet.durationSec, greaterThan(urban.durationSec));

    // Same stop_group never returns 0m / 0s, enforces min 60s.
    const p1 = RoutingStop(stopUid: 'KMB:1', operatorCode: 'KMB', mode: 'bus', stopCode: '1', nameZh: '甲', nameEn: 'Pole', lat: 22.28, lon: 114.15);
    const p2 = RoutingStop(stopUid: 'CTB:1', operatorCode: 'CTB', mode: 'bus', stopCode: '1', nameZh: '甲', nameEn: 'Pole', lat: 22.28, lon: 114.15);
    final grp = wm.estimateSameGroupTransfer(p1, p2);
    expect(grp.effectiveMeters, greaterThan(0.0));
    expect(grp.durationSec, 60);

    // Explicit MTR interchange pair table.
    const hok = RoutingStop(stopUid: 'AEL:HOK', operatorCode: 'AEL', mode: 'ael', stopCode: 'HOK', nameZh: '香港', nameEn: 'Hong Kong', lat: 22.2848, lon: 114.1581);
    const cen = RoutingStop(stopUid: 'MTR:CEN', operatorCode: 'MTR', mode: 'mtr', stopCode: 'CEN', nameZh: '中環', nameEn: 'Central', lat: 22.2819, lon: 114.1583);
    const tst = RoutingStop(stopUid: 'MTR:TST', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TST', nameZh: '尖沙咀', nameEn: 'Tsim Sha Tsui', lat: 22.2975, lon: 114.1722);
    const ets = RoutingStop(stopUid: 'MTR:ETS', operatorCode: 'MTR', mode: 'mtr', stopCode: 'ETS', nameZh: '尖東', nameEn: 'East Tsim Sha Tsui', lat: 22.2956, lon: 114.1753);
    const mef = RoutingStop(stopUid: 'MTR:MEF', operatorCode: 'MTR', mode: 'mtr', stopCode: 'MEF', nameZh: '美孚', nameEn: 'Mei Foo', lat: 22.3372, lon: 114.1376);
    const dih = RoutingStop(stopUid: 'MTR:DIH', operatorCode: 'MTR', mode: 'mtr', stopCode: 'DIH', nameZh: '鑽石山', nameEn: 'Diamond Hill', lat: 22.3400, lon: 114.2017);
    const adm = RoutingStop(stopUid: 'MTR:ADM', operatorCode: 'MTR', mode: 'mtr', stopCode: 'ADM', nameZh: '金鐘', nameEn: 'Admiralty', lat: 22.2790, lon: 114.1646);
    const nac = RoutingStop(stopUid: 'MTR:NAC', operatorCode: 'MTR', mode: 'mtr', stopCode: 'NAC', nameZh: '南昌', nameEn: 'Nam Cheong', lat: 22.3267, lon: 114.1534);
    expect(wm.mtrInterchangePenaltySec(hok, cen), 480); // 8m paid-area tunnel (ride-only)
    expect(wm.mtrInterchangePenaltySec(tst, ets), 600); // 10m pedestrian subway (ride-only)
    expect(wm.mtrInterchangePenaltySec(adm, adm, fromLine: 'EAL', toLine: 'ISL'), 300);
    expect(wm.mtrInterchangePenaltySec(mef, mef), 300);
    expect(wm.mtrInterchangePenaltySec(dih, dih), 240);
    expect(wm.mtrInterchangePenaltySec(adm, adm), 240);
    expect(wm.mtrInterchangePenaltySec(nac, nac), 180);

    // Deep-exit platform-to-exit penalties (ADM 2.5m, HKU 3.0m, SYP 3.0m, HOM 2.5m).
    const hku = RoutingStop(stopUid: 'MTR:HKU', operatorCode: 'MTR', mode: 'mtr', stopCode: 'HKU', nameZh: '香港大學', nameEn: 'HKU', lat: 22.2839, lon: 114.1356);
    const syp = RoutingStop(stopUid: 'MTR:SYP', operatorCode: 'MTR', mode: 'mtr', stopCode: 'SYP', nameZh: '西營盤', nameEn: 'Sai Ying Pun', lat: 22.2857, lon: 114.1426);
    const hom = RoutingStop(stopUid: 'MTR:HOM', operatorCode: 'MTR', mode: 'mtr', stopCode: 'HOM', nameZh: '何文田', nameEn: 'Ho Man Tin', lat: 22.3092, lon: 114.1825);
    expect(wm.deepExitPenaltyForStop(adm), 150);
    expect(wm.deepExitPenaltyForStop(hku), 180);
    expect(wm.deepExitPenaltyForStop(syp), 180);
    expect(wm.deepExitPenaltyForStop(hom), 150);
    expect(wm.deepExitPenaltyForStop(nac), 0);
    expect(defaultMtrInterchangeTable.where((e) => e.rideOnly).length, 2);
  });

  test('Schedule, holiday calendar, post-midnight first_last, headway cap, adult-only fare & unknown!=0', () {
    const cals = [
      RoutingServiceCalendar(
        routeUid: 'R1', serviceId: 'WK',
        mon: true, tue: true, wed: true, thu: true, fri: true, sat: false, sun: false, ph: false,
        startDate: '20260101', endDate: '20261231',
      ),
      RoutingServiceCalendar(
        routeUid: 'R1', serviceId: 'PH',
        mon: false, tue: false, wed: false, thu: false, fri: false, sat: false, sun: true, ph: true,
        startDate: '20260101', endDate: '20261231',
      ),
    ];
    final ex = {
      'WK|20261228': const [RoutingCalendarDate(serviceId: 'WK', date: '20261228', exceptionType: 2)],
    };
    // Monday with removal exception -> inactive WK.
    expect(activeServiceIds(calendars: cals, exceptionsByServiceDate: ex, date: DateTime(2026, 12, 28), isPublicHoliday: false), isEmpty);
    // Monday flagged as public holiday -> PH active!
    expect(activeServiceIds(calendars: cals, exceptionsByServiceDate: const {}, date: DateTime(2026, 12, 28), isPublicHoliday: true), {'PH'});

    // Post-midnight first_last (00:30 inside 05:30–25:00).
    const fl = [RoutingFirstLast(routeUid: 'R1', dayType: 'ALL', firstTime: '05:30:00', lastTime: '25:00:00')];
    expect(isWithinFirstLast(rows: fl, timeSec: 1800, date: DateTime(2026, 12, 28), isPublicHoliday: false), isTrue);
    expect(isWithinFirstLast(rows: fl, timeSec: 3 * 3600, date: DateTime(2026, 12, 28), isPublicHoliday: false), isFalse);

    // Wait capped at 15 min (900s) even for 60-min headway.
    final (wait, fromFreq) = estimateWaitSeconds(
      frequencies: const [RoutingFrequency(routeUid: 'R1', serviceId: 'WK', startTime: '06:00:00', endTime: '22:00:00', headwaySec: 3600)],
      activeServices: {'WK'},
      timeSec: 9 * 3600,
      config: const RoutingConfig(),
    );
    expect(fromFreq, isTrue);
    expect(wait, 900);

    // Elderly/JoyYou concession strictly excluded; missing adult fare returns null (unknown, never 0).
    const route = RoutingRoute(routeUid: 'MTR:ISL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'ISL', bound: 'O', svcType: '1');
    final unknownFare = resolveLegFare(
      route: route,
      fromStopUid: 'A',
      toStopUid: 'B',
      fromSeq: 1,
      toSeq: 2,
      date: DateTime(2026, 12, 28),
      isPublicHoliday: false,
      fareMatrixByPair: {
        'A|B': const [
          RoutingFareMatrixEntry(fromStopUid: 'A', toStopUid: 'B', fareType: 'oct_elderly', cents: 200),
          RoutingFareMatrixEntry(fromStopUid: 'A', toStopUid: 'B', fareType: 'oct_joyyou_60', cents: 200),
        ],
      },
      fareStages: const [],
    );
    expect(unknownFare.known, isFalse);
    expect(unknownFare.cents, isNull);
    expect(unknownFare.source, 'unknown');
  });

  test('Multi-entrance VenueAnchor selects best real entrance and explicit BBI only applies when configured', () {
    const s1 = RoutingStop(stopUid: 'KMB:A', operatorCode: 'KMB', mode: 'bus', stopCode: 'A', nameZh: '甲', nameEn: 'Stop A', lat: 22.3000, lon: 114.1700);
    const s2 = RoutingStop(stopUid: 'KMB:B', operatorCode: 'KMB', mode: 'bus', stopCode: 'B', nameZh: '乙', nameEn: 'Stop B', lat: 22.3100, lon: 114.1700);
    const s3 = RoutingStop(stopUid: 'CTB:C', operatorCode: 'CTB', mode: 'bus', stopCode: 'C', nameZh: '丙', nameEn: 'Stop C', lat: 22.3200, lon: 114.1700);
    final graph = RoutingGraph(
      stops: const [s1, s2, s3],
      routes: const [
        RoutingRoute(routeUid: 'KMB:1:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '1', bound: 'O', svcType: '1', bbiSchemeId: 'S1'),
        RoutingRoute(routeUid: 'CTB:2:O:1', operatorCode: 'CTB', mode: 'bus', routeCode: '2', bound: 'O', svcType: '1', bbiSchemeId: 'S2'),
      ],
      routeStops: const [
        RoutingRouteStop(routeUid: 'KMB:1:O:1', seq: 1, stopUid: 'KMB:A'),
        RoutingRouteStop(routeUid: 'KMB:1:O:1', seq: 2, stopUid: 'KMB:B'),
        RoutingRouteStop(routeUid: 'CTB:2:O:1', seq: 1, stopUid: 'KMB:B'),
        RoutingRouteStop(routeUid: 'CTB:2:O:1', seq: 2, stopUid: 'CTB:C'),
      ],
      fareStages: const [
        RoutingFareStage(routeUid: 'KMB:1:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 600),
        RoutingFareStage(routeUid: 'CTB:2:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 700),
      ],
      explicitBbiDiscounts: const [
        ExplicitBbiDiscount(fromSchemeId: 'S1', toSchemeId: 'S2', discountCents: 200),
      ],
    );
    const origin = VenueAnchor(
      id: 'mall',
      nameEn: 'Multi-Exit Mall',
      entrances: [
        EntrancePoint(id: 'mall:far', lat: 22.2950, lon: 114.1700, labelEn: 'Far Exit'),
        EntrancePoint(id: 'mall:near', lat: 22.2999, lon: 114.1700, labelEn: 'Near Exit'),
      ],
      isCentroidFallback: false,
    );
    final res = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: origin,
        destination: _pt('dest', 'Dest', 22.3200, 114.1700),
        departureTime: DateTime(2026, 12, 28, 9, 0),
      ),
    );
    expect(res.itineraries, isNotEmpty);
    final best = res.itineraries.first;
    final access = best.legs.first as WalkLeg;
    expect(access.fromId, 'mall:near');
    expect(access.isCentroidFallback, isFalse);
    // Explicit BBI discount applied: 600 + 700 - 200 = 1100 cents.
    expect(best.totalFareCents, 1100);
    expect(best.transitLegs.last.bbiAppliedCents, 200);
  });

  test('SqliteRoutingLoader loads bundled DDL v2 seed DB with zero excluded agencies', () async {
    sqfliteFfiInit();
    final seedFile = File('assets/seed/hophk_seed.db');
    expect(seedFile.existsSync(), isTrue);
    final db = await databaseFactoryFfi.openDatabase(
      seedFile.absolute.path,
      options: OpenDatabaseOptions(readOnly: true),
    );
    try {
      final graph = await loadRoutingGraphFromDb(db);
      expect(graph.routes, isNotEmpty);
      expect(graph.stops, isNotEmpty);
      expect(graph.excludedRouteCount, 0);
      expect(graph.excludedStopCount, 0);
    } finally {
      await db.close();
    }
  });

  test('Old-repo amendments (seq 41-42): AEL isolation, prefilter, buffer, wait cap, fallbacks, elderly list', () {
    // 1. Sprawling station pre-filter buffer & explicit wait cap constants.
    expect(kSprawlingStationPrefilterBufferMeters, 550.0);
    expect(kExplicitBusMaxWaitSec, 10800); // 180 min

    // 2. Transfer feasibility buffer = round(0.15 * hw).clamp(120, 300).
    expect(minTransferBufferSec(600), 120); // 90 -> clamped to 2m
    expect(minTransferBufferSec(1200), 180); // 180s = 3m
    expect(minTransferBufferSec(3600), 300); // 540 -> clamped to 5m

    // 3. 2026-04-03 elderly-concession exclusion list.
    for (final (op, code) in [
      ('LWB', 'A33X'),
      ('CTB', 'NA11'),
      ('AEL', 'AEL'),
      ('KMB', '848'),
      ('KMB', '872X'),
      ('KMB', '893'),
      ('KMB', 'P960'),
      ('KMB', 'P968'),
      ('CTB', 'H1'),
      ('CTB', 'HK1'),
    ]) {
      final r = RoutingRoute(routeUid: '$op:$code:O:1', operatorCode: op, mode: 'bus', routeCode: code, bound: 'O', svcType: '1');
      expect(isElderlyConcessionExcluded(r), isTrue, reason: 'Expected $op:$code excluded');
    }
    const regular = RoutingRoute(routeUid: 'KMB:1A:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '1A', bound: 'O', svcType: '1');
    expect(isElderlyConcessionExcluded(regular), isFalse);

    // 4. AEL / premium dominance via Pareto + fallback isolation (no blanket hard ban!).
    final graph = _buildGoldenHkGraph();
    final resDomestic = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('kow', 'Kowloon', 22.3049, 114.1615),
        destination: _pt('tsy', 'Tsing Yi', 22.3584, 114.1071),
        departureTime: DateTime(2026, 12, 28, 9, 0),
      ),
    );
    expect(resDomestic.itineraries, isNotEmpty);
    expect(resDomestic.itineraries.every((it) => it.transitLegs.every((l) => l.operatorCode != 'AEL')), isTrue);
    // Dominated AEL is demoted to isolated fallbackItineraries (isHigherFareFallback == true).
    expect(resDomestic.fallbackItineraries.any((it) => it.isHigherFareFallback && it.transitLegs.any((l) => l.operatorCode == 'AEL')), isTrue);

    // 5. Fallback isolation flag fields default false / 0 on primary Pareto results.
    for (final it in resDomestic.itineraries) {
      expect(it.isHigherFareFallback, isFalse);
      expect(it.isWalkRadiusFallback, isFalse);
      expect(it.backtrackPenaltySec, 0);
    }

    // 6. Paid-area tunnel CEN<->HOK is never emitted as a walk-only journey.
    final resTunnel = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: _pt('cen', 'Central', 22.2819, 114.1583),
        destination: _pt('hok', 'Hong Kong', 22.2848, 114.1581),
        departureTime: DateTime(2026, 12, 28, 9, 0),
      ),
    );
    expect(
      resTunnel.itineraries.every((it) => !it.walkLegs.any((w) => w.isMtrInterchange && it.transitLegs.isEmpty)),
      isTrue,
    );
  });

  test('T13-fix1: circular wrap, one-way vs two-way section fares, AEL non-banned when sole fast option, curve guard, branch & joint-op dedup', () {
    final dt = DateTime(2026, 12, 28, 9, 0);

    // 1. Circular route (296A): A -> B -> C -> D -> A (wrapped segment C -> B without dup stop).
    final circGraph = RoutingGraph(
      stops: const [
        RoutingStop(stopUid: 'KMB:CA', operatorCode: 'KMB', mode: 'bus', stopCode: 'CA', nameZh: '甲', nameEn: 'A', lat: 22.3100, lon: 114.2500),
        RoutingStop(stopUid: 'KMB:CB', operatorCode: 'KMB', mode: 'bus', stopCode: 'CB', nameZh: '乙', nameEn: 'B', lat: 22.3180, lon: 114.2580),
        RoutingStop(stopUid: 'KMB:CC', operatorCode: 'KMB', mode: 'bus', stopCode: 'CC', nameZh: '丙', nameEn: 'C', lat: 22.3260, lon: 114.2500),
        RoutingStop(stopUid: 'KMB:CD', operatorCode: 'KMB', mode: 'bus', stopCode: 'CD', nameZh: '丁', nameEn: 'D', lat: 22.3180, lon: 114.2420),
      ],
      routes: const [
        RoutingRoute(routeUid: 'KMB:296A:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '296A', bound: 'O', svcType: '1', origZh: '循環', destEn: 'CIRCULAR'),
      ],
      routeStops: const [
        RoutingRouteStop(routeUid: 'KMB:296A:O:1', seq: 1, stopUid: 'KMB:CA'),
        RoutingRouteStop(routeUid: 'KMB:296A:O:1', seq: 2, stopUid: 'KMB:CB'),
        RoutingRouteStop(routeUid: 'KMB:296A:O:1', seq: 3, stopUid: 'KMB:CC'),
        RoutingRouteStop(routeUid: 'KMB:296A:O:1', seq: 4, stopUid: 'KMB:CD'),
        RoutingRouteStop(routeUid: 'KMB:296A:O:1', seq: 5, stopUid: 'KMB:CA'),
      ],
      fareStages: const [
        RoutingFareStage(routeUid: 'KMB:296A:O:1', fromSeq: 1, toSeq: 5, dayType: 'ALL', fareFullCents: 560),
      ],
    );
    final resCirc = JourneyRouter(circGraph).plan(
      RoutingQuery(
        origin: _pt('co', 'C', 22.3260, 114.2500),
        destination: _pt('cd', 'B', 22.3180, 114.2580),
        departureTime: dt,
        config: const RoutingConfig(maxAccessWalkMeters: 200, maxEgressWalkMeters: 200),
      ),
    );
    expect(resCirc.itineraries, isNotEmpty);
    final circLeg = resCirc.itineraries.first.transitLegs.single;
    expect(circLeg.routeCode, '296A');
    expect(circLeg.fromSeq, 3);
    expect(circLeg.toSeq, 2); // Wrapped around terminus cleanly!
    expect(circLeg.fareCents, 560);

    // 2. One-way vs two-way section fares.
    const xhRoute = RoutingRoute(routeUid: 'KMB+CTB:930:O:1', operatorCode: 'KMB+CTB', mode: 'bus', routeCode: '930', bound: 'O', svcType: '1', isJointOp: true);
    const stagesOneWay = [
      RoutingFareStage(routeUid: 'KMB+CTB:930:O:1', fromSeq: 1, toSeq: 4, dayType: 'ALL', fareFullCents: 2580, isTwoWaySection: false),
      RoutingFareStage(routeUid: 'KMB+CTB:930:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1100, isTwoWaySection: false),
      RoutingFareStage(routeUid: 'KMB+CTB:930:O:1', fromSeq: 3, toSeq: 4, dayType: 'ALL', fareFullCents: 980, isTwoWaySection: false),
    ];
    // Alighting early (1 -> 2) with one-way stages STILL charges full fare 2580!
    final earlyOneWay = resolveLegFare(
      route: xhRoute, fromStopUid: 'S1', toStopUid: 'S2', fromSeq: 1, toSeq: 2, routeMaxSeq: 4,
      date: dt, isPublicHoliday: false, fareMatrixByPair: const {}, fareStages: stagesOneWay,
    );
    expect(earlyOneWay.cents, 2580);
    expect(earlyOneWay.source, 'fare_stage:one_way:ALL');
    // Boarding mid-route (3 -> 4) lowers fare to 980!
    final midBoard = resolveLegFare(
      route: xhRoute, fromStopUid: 'S3', toStopUid: 'S4', fromSeq: 3, toSeq: 4, routeMaxSeq: 4,
      date: dt, isPublicHoliday: false, fareMatrixByPair: const {}, fareStages: stagesOneWay,
    );
    expect(midBoard.cents, 980);
    // Explicit two-way section fare (1 -> 2) DOES lower fare on early alight!
    const stagesTwoWay = [
      RoutingFareStage(routeUid: 'KMB+CTB:930:O:1', fromSeq: 1, toSeq: 4, dayType: 'ALL', fareFullCents: 2580, isTwoWaySection: false),
      RoutingFareStage(routeUid: 'KMB+CTB:930:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1100, isTwoWaySection: true),
    ];
    final earlyTwoWay = resolveLegFare(
      route: xhRoute, fromStopUid: 'S1', toStopUid: 'S2', fromSeq: 1, toSeq: 2, routeMaxSeq: 4,
      date: dt, isPublicHoliday: false, fareMatrixByPair: const {}, fareStages: stagesTwoWay,
    );
    expect(earlyTwoWay.cents, 1100);
    expect(earlyTwoWay.source, 'fare_stage:two_way:ALL');

    // 3. AEL is NOT blanket hard-banned when it is the sole/only option on a domestic link.
    final aelOnlyGraph = RoutingGraph(
      stops: const [
        RoutingStop(stopUid: 'AEL:KOW', operatorCode: 'AEL', mode: 'ael', stopCode: 'KOW', nameZh: '九龍', nameEn: 'Kowloon', lat: 22.3050, lon: 114.1616),
        RoutingStop(stopUid: 'AEL:TSY', operatorCode: 'AEL', mode: 'ael', stopCode: 'TSY', nameZh: '青衣', nameEn: 'Tsing Yi', lat: 22.3585, lon: 114.1072),
      ],
      routes: const [
        RoutingRoute(routeUid: 'AEL:AEL:O:1', operatorCode: 'AEL', mode: 'ael', routeCode: 'AEL', bound: 'O', svcType: '1'),
      ],
      routeStops: const [
        RoutingRouteStop(routeUid: 'AEL:AEL:O:1', seq: 1, stopUid: 'AEL:KOW'),
        RoutingRouteStop(routeUid: 'AEL:AEL:O:1', seq: 2, stopUid: 'AEL:TSY'),
      ],
      fareStages: const [
        RoutingFareStage(routeUid: 'AEL:AEL:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 7000),
      ],
    );
    final resAelOnly = JourneyRouter(aelOnlyGraph).plan(
      RoutingQuery(origin: _pt('k', 'Kowloon', 22.3050, 114.1616), destination: _pt('t', 'Tsing Yi', 22.3585, 114.1072), departureTime: dt),
    );
    expect(resAelOnly.itineraries, isNotEmpty);
    expect(resAelOnly.itineraries.first.transitLegs.single.operatorCode, 'AEL');

    // 4. Curved corridor (e.g. Tsing Ma / CHT / TKO arc ~1.6km sideways) is NOT falsely pruned.
    final curveGraph = RoutingGraph(
      stops: const [
        RoutingStop(stopUid: 'KMB:CS1', operatorCode: 'KMB', mode: 'bus', stopCode: 'CS1', nameZh: '起', nameEn: 'Start', lat: 22.3000, lon: 114.1000),
        RoutingStop(stopUid: 'KMB:CS2', operatorCode: 'KMB', mode: 'bus', stopCode: 'CS2', nameZh: '橋', nameEn: 'Bridge Arc', lat: 22.3160, lon: 114.0880),
        RoutingStop(stopUid: 'KMB:CS3', operatorCode: 'KMB', mode: 'bus', stopCode: 'CS3', nameZh: '終', nameEn: 'End', lat: 22.3000, lon: 114.0700),
      ],
      routes: const [
        RoutingRoute(routeUid: 'KMB:279X:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '279X', bound: 'O', svcType: '1'),
      ],
      routeStops: const [
        RoutingRouteStop(routeUid: 'KMB:279X:O:1', seq: 1, stopUid: 'KMB:CS1'),
        RoutingRouteStop(routeUid: 'KMB:279X:O:1', seq: 2, stopUid: 'KMB:CS2'),
        RoutingRouteStop(routeUid: 'KMB:279X:O:1', seq: 3, stopUid: 'KMB:CS3'),
      ],
      fareStages: const [
        RoutingFareStage(routeUid: 'KMB:279X:O:1', fromSeq: 1, toSeq: 3, dayType: 'ALL', fareFullCents: 1200),
      ],
    );
    final resCurve = JourneyRouter(curveGraph).plan(
      RoutingQuery(origin: _pt('s1', 'Start', 22.3000, 114.1000), destination: _pt('s3', 'End', 22.3000, 114.0700), departureTime: dt),
    );
    expect(resCurve.itineraries, isNotEmpty);
    expect(resCurve.itineraries.first.transitLegs.single.routeCode, '279X');

    // 5. MTR branch (EAL LMC/LOW, TKL POA/LHP) & joint-op (KMB+CTB/LWB+CTB) Pareto dedup.
    final dedupGraph = RoutingGraph(
      stops: const [
        RoutingStop(stopUid: 'MTR:EXC', operatorCode: 'MTR', mode: 'mtr', stopCode: 'EXC', nameZh: '會展', nameEn: 'Exhibition', lat: 22.2812, lon: 114.1753),
        RoutingStop(stopUid: 'MTR:SHS', operatorCode: 'MTR', mode: 'mtr', stopCode: 'SHS', nameZh: '上水', nameEn: 'Sheung Shui', lat: 22.5011, lon: 114.1281),
        RoutingStop(stopUid: 'MTR:LMC', operatorCode: 'MTR', mode: 'mtr', stopCode: 'LMC', nameZh: '落馬洲', nameEn: 'Lok Ma Chau', lat: 22.5144, lon: 114.0658),
        RoutingStop(stopUid: 'MTR:LOW', operatorCode: 'MTR', mode: 'mtr', stopCode: 'LOW', nameZh: '羅湖', nameEn: 'Lo Wu', lat: 22.5283, lon: 114.1133),
        RoutingStop(stopUid: 'KMB:J1', operatorCode: 'KMB', mode: 'bus', stopCode: 'J1', nameZh: '甲', nameEn: 'J1', lat: 22.3200, lon: 114.1700),
        RoutingStop(stopUid: 'KMB:J2', operatorCode: 'KMB', mode: 'bus', stopCode: 'J2', nameZh: '乙', nameEn: 'J2', lat: 22.2800, lon: 114.1800),
      ],
      routes: const [
        RoutingRoute(routeUid: 'MTR:EAL:O:LMC', operatorCode: 'MTR', mode: 'mtr', routeCode: 'EAL', bound: 'O', svcType: 'LMC'),
        RoutingRoute(routeUid: 'MTR:EAL:O:LOW', operatorCode: 'MTR', mode: 'mtr', routeCode: 'EAL', bound: 'O', svcType: '1'),
        RoutingRoute(routeUid: 'KMB:101:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '101', bound: 'O', svcType: '1'),
        RoutingRoute(routeUid: 'CTB:101:O:1', operatorCode: 'CTB', mode: 'bus', routeCode: '101', bound: 'O', svcType: '1'),
        RoutingRoute(routeUid: 'KMB+CTB:101:O:1', operatorCode: 'KMB+CTB', mode: 'bus', routeCode: '101', bound: 'O', svcType: '1', isJointOp: true),
      ],
      routeStops: const [
        RoutingRouteStop(routeUid: 'MTR:EAL:O:LMC', seq: 1, stopUid: 'MTR:EXC'),
        RoutingRouteStop(routeUid: 'MTR:EAL:O:LMC', seq: 2, stopUid: 'MTR:SHS'),
        RoutingRouteStop(routeUid: 'MTR:EAL:O:LMC', seq: 3, stopUid: 'MTR:LMC'),
        RoutingRouteStop(routeUid: 'MTR:EAL:O:LOW', seq: 1, stopUid: 'MTR:EXC'),
        RoutingRouteStop(routeUid: 'MTR:EAL:O:LOW', seq: 2, stopUid: 'MTR:SHS'),
        RoutingRouteStop(routeUid: 'MTR:EAL:O:LOW', seq: 3, stopUid: 'MTR:LOW'),
        RoutingRouteStop(routeUid: 'KMB:101:O:1', seq: 1, stopUid: 'KMB:J1'),
        RoutingRouteStop(routeUid: 'KMB:101:O:1', seq: 2, stopUid: 'KMB:J2'),
        RoutingRouteStop(routeUid: 'CTB:101:O:1', seq: 1, stopUid: 'KMB:J1'),
        RoutingRouteStop(routeUid: 'CTB:101:O:1', seq: 2, stopUid: 'KMB:J2'),
        RoutingRouteStop(routeUid: 'KMB+CTB:101:O:1', seq: 1, stopUid: 'KMB:J1'),
        RoutingRouteStop(routeUid: 'KMB+CTB:101:O:1', seq: 2, stopUid: 'KMB:J2'),
      ],
      fareStages: const [
        RoutingFareStage(routeUid: 'MTR:EAL:O:LMC', fromSeq: 1, toSeq: 3, dayType: 'ALL', fareFullCents: 4600),
        RoutingFareStage(routeUid: 'MTR:EAL:O:LOW', fromSeq: 1, toSeq: 3, dayType: 'ALL', fareFullCents: 4600),
        RoutingFareStage(routeUid: 'KMB:101:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1150),
        RoutingFareStage(routeUid: 'CTB:101:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1150),
        RoutingFareStage(routeUid: 'KMB+CTB:101:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1150),
      ],
    );
    // Shared trunk EXC -> SHS must collapse EAL LMC & LOW branches to 1 slot!
    final resTrunk = JourneyRouter(dedupGraph).plan(
      RoutingQuery(origin: _pt('e', 'EXC', 22.2812, 114.1753), destination: _pt('sh', 'SHS', 22.5011, 114.1281), departureTime: dt),
    );
    expect(resTrunk.itineraries.length, 1);
    // Branch destination LMC still routes cleanly to LMC!
    final resLmc = JourneyRouter(dedupGraph).plan(
      RoutingQuery(origin: _pt('e', 'EXC', 22.2812, 114.1753), destination: _pt('lmc', 'LMC', 22.5144, 114.0658), departureTime: dt),
    );
    expect(resLmc.itineraries.first.transitLegs.single.routeUid, 'MTR:EAL:O:LMC');
    // Joint-op KMB+CTB:101 + KMB:101 + CTB:101 collapse to 1 Pareto slot!
    final resJoint = JourneyRouter(dedupGraph).plan(
      RoutingQuery(origin: _pt('j1', 'J1', 22.3200, 114.1700), destination: _pt('j2', 'J2', 22.2800, 114.1800), departureTime: dt),
    );
    expect(resJoint.itineraries.length, 1);
  });

  test('T25b: NLB day_type fare selection matches weekday on Mon-Sat and holiday on Sun/PH', () {
    const nlbRoute = RoutingRoute(
      routeUid: 'NLB:1:O:1',
      operatorCode: 'NLB',
      mode: 'BUS',
      routeCode: '1',
      bound: 'O',
      svcType: '1',
    );
    const stages = [
      RoutingFareStage(routeUid: 'NLB:1:O:1', fromSeq: 1, toSeq: 10, dayType: 'weekday', fareFullCents: 1180),
      RoutingFareStage(routeUid: 'NLB:1:O:1', fromSeq: 1, toSeq: 10, dayType: 'holiday', fareFullCents: 1850),
    ];
    int? fareOn(DateTime date, {bool ph = false}) => resolveLegFare(
          route: nlbRoute,
          fromStopUid: 'S1',
          toStopUid: 'S10',
          fromSeq: 1,
          toSeq: 10,
          date: date,
          isPublicHoliday: ph,
          fareMatrixByPair: const {},
          fareStages: stages,
          routeMaxSeq: 10,
        ).cents;

    // Mon 2026-12-28 (weekday) -> 1180
    expect(fareOn(DateTime(2026, 12, 28)), 1180);
    // Sat 2026-12-26 (Saturday = weekday fare for NLB) -> 1180
    expect(fareOn(DateTime(2026, 12, 26)), 1180);
    // Sun 2026-12-27 (Sunday = holiday fare) -> 1850
    expect(fareOn(DateTime(2026, 12, 27)), 1850);
    // Mon 2026-12-28 flagged Public Holiday -> 1850
    expect(fareOn(DateTime(2026, 12, 28), ph: true), 1850);
  });
}
