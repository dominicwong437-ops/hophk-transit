import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/traffic_news_filter.dart';
import 'package:hophk_transit/disruptions/disruption_models.dart';
import 'package:hophk_transit/routing/disruption_overlay.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';

void main() {
  group('Batch E Item 2: Nearby departures deduplication (A34 case)', () {
    const stopA = TransitStop(
      stopUid: 'LWB:STOP_A',
      operatorCode: 'LWB',
      mode: 'bus',
      stopCode: 'A',
      nameEn: 'Tuen Mun Town Plaza',
      nameZh: '屯門市廣場',
      lat: 22.393,
      lon: 113.976,
    );
    const stopB = TransitStop(
      stopUid: 'LWB:STOP_B',
      operatorCode: 'LWB',
      mode: 'bus',
      stopCode: 'B',
      nameEn: 'Tuen Mun Station',
      nameZh: '屯門站',
      lat: 22.395,
      lon: 113.973,
    );
    const routeA34Out = TransitRoute(
      routeUid: 'LWB:A34:O:1',
      operatorCode: 'LWB',
      mode: 'bus',
      routeCode: 'A34',
      bound: 'O',
      svcType: '1',
      isJointOp: false,
      origEn: 'Hung Shui Kiu',
      origZh: '洪水橋',
      destEn: 'Airport',
      destZh: '機場',
    );
    const routeA34In = TransitRoute(
      routeUid: 'LWB:A34:I:1',
      operatorCode: 'LWB',
      mode: 'bus',
      routeCode: 'A34',
      bound: 'I',
      svcType: '1',
      isJointOp: false,
      origEn: 'Airport',
      origZh: '機場',
      destEn: 'Hung Shui Kiu',
      destZh: '洪水橋',
    );

    test('collapses duplicate A34 (route, stop, dest) keeping freshest row', () {
      final rows = [
        const NearbyDepartureRow(
          stop: stopA,
          route: routeA34Out,
          distanceMeters: 120,
          walkMinutes: 2,
          etaLabel: '— 分',
          statusTone: ServiceStatusTone.normal,
          isLive: false,
        ),
        const NearbyDepartureRow(
          stop: stopA,
          route: routeA34Out,
          distanceMeters: 120,
          walkMinutes: 2,
          etaLabel: '5 分',
          statusTone: ServiceStatusTone.normal,
          isLive: true,
        ),
        const NearbyDepartureRow(
          stop: stopB,
          route: routeA34Out,
          distanceMeters: 250,
          walkMinutes: 4,
          etaLabel: '8 分',
          statusTone: ServiceStatusTone.normal,
          isLive: true,
        ),
        const NearbyDepartureRow(
          stop: stopA,
          route: routeA34In,
          distanceMeters: 120,
          walkMinutes: 2,
          etaLabel: '12 分',
          statusTone: ServiceStatusTone.normal,
          isLive: true,
        ),
      ];

      final deduped = deduplicateNearbyDepartures(rows);
      expect(deduped.length, 3);
      expect(deduped[0].etaLabel, '5 分');
      expect(deduped[0].isLive, isTrue);
      expect(deduped[1].stop.stopUid, 'LWB:STOP_B');
      expect(deduped[2].route.bound, 'I');
    });
  });

  group('Batch E Item 3: News filter excludes ONLY HSR & Mainland news', () {
    TrafficIncident inc(String id, String titleCn, String titleEn) {
      final now = DateTime.utc(2026, 12, 29);
      return TrafficIncident(
        id: id,
        titleCn: titleCn,
        titleEn: titleEn,
        contentCn: '',
        contentEn: '',
        statusCn: '最新消息',
        statusEn: 'active',
        observedAtUtc: now,
        expiresAtUtc: now.add(const Duration(minutes: 90)),
        severity: DisruptionSeverity.delayed,
        isRail: false,
        isCleared: false,
      );
    }

    test('filters HSR/mainland while passing all HK local transport modes', () {
      final corpus = [
        inc('1', '高鐵西九龍站列車延誤', 'High Speed Rail West Kowloon delay'),
        inc('2', 'XRL 班次調整', 'XRL service adjustment'),
        inc('3', '內地口岸交通繁忙', 'Mainland boundary crossing congestion'),
        inc('4', '九巴 101 改道', 'KMB 101 diversion'),
        inc('5', '城巴 79X 特別安排', 'CTB 79X special arrangement'),
        inc('6', '專線小巴 45 暫停', 'GMB 45 suspended'),
        inc('7', '港鐵機場快綫服務正常', 'MTR Airport Express normal service'),
        inc('8', '輕鐵 610 訊號故障', 'Light Rail 610 signal fault'),
        inc('9', '電車服務受阻', 'Tram service disrupted'),
        inc('10', '渡輪航班延誤', 'Ferry sailing delayed'),
      ];

      final kept = filterHkLocalIncidents(corpus);
      expect(kept.map((e) => e.id).toList(), ['4', '5', '6', '7', '8', '9', '10']);
      expect(corpus.length - kept.length, 3);
    });
  });
}
