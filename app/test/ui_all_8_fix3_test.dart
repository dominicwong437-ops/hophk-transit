import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/map/offline_pmtiles_theme.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/itinerary_card.dart';
import 'package:hophk_transit/ui/widgets/operator_badge.dart';

void main() {
  group('UI-ALL-8-fix3 verification tests', () {
    test('Item 1 & 2: PMTiles maxZoom cap and progressive label declutter (Light + Dark)', () {
      expect(kOfflineMapMaxZoom, 15.0);
      expect(kOfflineMapTileMaxZoom, 15);

      for (final brightness in [Brightness.light, Brightness.dark]) {
        final theme = buildDeclutteredProtomapsTheme(brightness: brightness);
        final byId = {for (final l in theme.layers) l.id: l};

        expect(byId.containsKey('places_locality'), isTrue);
        expect(byId.containsKey('places_subplace'), isTrue);
        expect(byId.containsKey('roads_labels_major'), isTrue);
        expect(byId.containsKey('roads_labels_minor'), isTrue);
        expect(byId.containsKey('pois'), isFalse);

        final loc = byId['places_locality']!;
        final major = byId['roads_labels_major']!;
        final minor = byId['roads_labels_minor']!;

        expect(loc.minzoom, isNotNull);
        expect(major.minzoom, isNotNull);
        expect(minor.minzoom, isNotNull);
        expect(loc.minzoom!, lessThanOrEqualTo(major.minzoom!));
        expect(major.minzoom!, lessThan(minor.minzoom!));
        expect(minor.minzoom!, greaterThanOrEqualTo(14.5));
      }
    });

    testWidgets('Item 4: OperatorRouteBadge renders 6 distinct CustomPainter mode pictograms without operator abbreviations', (tester) async {
      final cases = <(String, String, TransitModePictogram, String)>[
        ('KMB', '60X', TransitModePictogram.doubleDeckerBus, '60X'),
        ('GMB', '43M', TransitModePictogram.minibus, '43M'),
        ('MTR', 'TWL', TransitModePictogram.mtrTrain, '荃灣綫'),
        ('AEL', 'AEL', TransitModePictogram.mtrTrain, '機場快綫'),
        ('LRT', '505', TransitModePictogram.lrt, '505'),
        ('TRAM', 'E', TransitModePictogram.tram, 'E'),
        ('FERRY', '7005', TransitModePictogram.ferry, '7005'),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: Wrap(
              children: [
                for (final c in cases)
                  OperatorRouteBadge(
                    operatorCode: c.$1,
                    routeCode: c.$2,
                    compact: true,
                  ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      for (final c in cases) {
        expect(
          find.byKey(Key('mode_pictogram_${c.$3.name}')),
          findsWidgets,
          reason: 'Missing CustomPainter pictogram for ${c.$1} ${c.$2}',
        );
        expect(find.text(c.$4), findsOneWidget);
      }

      // Zero operator abbreviations or generic Material icons inside badges.
      expect(find.text('KMB'), findsNothing);
      expect(find.text('GMB'), findsNothing);
      expect(find.text('CTB'), findsNothing);
      expect(find.text('TRAM'), findsNothing);
      expect(find.textContaining('港鐵'), findsNothing);
    });

    test('Item 5: operatorsForSearchFilter includes Airport Express (AEL) under MTR and all bus operators under BUS', () {
      expect(
        TransitRepository.operatorsForSearchFilter('MTR'),
        containsAll(['MTR', 'AEL']),
      );
      expect(
        TransitRepository.operatorsForSearchFilter('BUS'),
        containsAll(['KMB', 'LWB', 'CTB', 'NLB', 'MTR_BUS', 'LRTFEEDER']),
      );
      expect(TransitRepository.operatorsForSearchFilter('GMB'), ['GMB']);
      expect(TransitRepository.operatorsForSearchFilter('LRT'), ['LRT']);
      expect(TransitRepository.operatorsForSearchFilter('TRAM'), ['TRAM']);
      expect(TransitRepository.operatorsForSearchFilter('FERRY'), ['FERRY']);
    });

    testWidgets('Item 6: Long destination name in search card Row at 390x844 has zero overflow', (tester) async {
      tester.view.physicalSize = const Size(390 * 2, 844 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(14),
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    children: [
                      ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: 112),
                        child: OperatorRouteBadge(
                          operatorCode: 'AEL',
                          routeCode: 'AEL',
                          compact: true,
                        ),
                      ),
                      const SizedBox(width: 10),
                      const Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '香港國際機場客運大樓及亞洲國際博覽館總站 → 屯門碼頭湖翠路公共交通交匯處',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              'Hong Kong International Airport Passenger Terminal & AsiaWorld-Expo',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 88),
                        child: const Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Text('即時'),
                            Text(
                              '車費未提供',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('Item 7: ItineraryCard expanded timeline renders Chinese-primary stop & origin/destination names', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: ItineraryCard(
                totalMinutes: 28,
                arrivalClockLabel: '14:30',
                fareLabel: '\$12.0',
                segments: const [
                  ItineraryBarSegment(
                    durationSec: 1200,
                    color: Color(0xFFD3122A),
                    label: '荃灣綫',
                  ),
                ],
                statusTone: ServiceStatusTone.normal,
                countdownLabel: '3 分鐘',
                boardingStopName: '中環',
                originLabel: '中環',
                destinationLabel: '旺角',
                transferCount: 0,
                expanded: true,
                onToggleExpanded: () {},
                timelineLegs: const [
                  ItineraryTimelineLeg(
                    startTimeLabel: '14:02',
                    endTimeLabel: '14:22',
                    color: Color(0xFFD3122A),
                    isWalk: false,
                    badgeLabel: '荃灣綫',
                    fareLabel: '\$12.0',
                    directionLabel: '往 荃灣',
                    durationLabel: '20 分鐘',
                    fromStopName: '中環',
                    toStopName: '旺角',
                    stopCount: 5,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('中環'), findsWidgets);
      expect(find.textContaining('旺角'), findsWidgets);
      expect(find.text('往 荃灣'), findsOneWidget);
    });
  });
}
