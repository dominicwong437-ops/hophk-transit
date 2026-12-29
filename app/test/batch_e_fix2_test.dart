import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/ui/favourites_placeholder_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:material_ui/material_ui.dart';

class _NoOpRepository extends Fake implements TransitRepository {}

void main() {
  group('Batch E-fix2: Favourites 屋企/公司 settable & edit flow', () {
    late Directory tmpDir;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('hophk_batch_e_fix2_');
    });

    tearDown(() {
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    testWidgets(
      'unset -> pick & persist -> tap plans to saved place -> edit updates both Home & Work',
      (tester) async {
        final prefs = AppPreferencesController(
          supportDirProvider: () async => tmpDir,
        );
        final planned = <FavouriteStop>[];
        var homePickCount = 0;
        var workPickCount = 0;

        await tester.pumpWidget(
          AppPreferencesScope(
            controller: prefs,
            child: MaterialApp(
              theme: HopHkTheme.lightTheme(),
              home: FavouritesTabScreen(
                repository: _NoOpRepository(),
                etaCoordinator: EtaCoordinator(),
                onOpenPlanner: () {},
                onPlanToSavedPlace: planned.add,
                onPickCommutePlace: (ctx, slotTitle) async {
                  if (slotTitle == '屋企') {
                    homePickCount += 1;
                    return homePickCount == 1
                        ? const FavouriteStop(
                            stopUid: 'KMB:HOME_1',
                            nameEn: 'Central Pier',
                            nameZh: '[CTB] 中環碼頭',
                            operatorCode: 'CTB',
                            mode: 'bus',
                            stopCode: 'H1',
                            lat: 22.286,
                            lon: 114.158,
                          )
                        : const FavouriteStop(
                            stopUid: 'KMB:HOME_2',
                            nameEn: 'Wan Chai',
                            nameZh: '灣仔',
                            operatorCode: 'KMB',
                            mode: 'bus',
                            stopCode: 'H2',
                            lat: 22.278,
                            lon: 114.173,
                          );
                  } else {
                    workPickCount += 1;
                    return workPickCount == 1
                        ? const FavouriteStop(
                            stopUid: 'CTB:WORK_1',
                            nameEn: 'Admiralty',
                            nameZh: '金鐘',
                            operatorCode: 'CTB',
                            mode: 'bus',
                            stopCode: 'W1',
                            lat: 22.279,
                            lon: 114.165,
                          )
                        : const FavouriteStop(
                            stopUid: 'CTB:WORK_2',
                            nameEn: 'Causeway Bay',
                            nameZh: '銅鑼灣',
                            operatorCode: 'CTB',
                            mode: 'bus',
                            stopCode: 'W2',
                            lat: 22.280,
                            lon: 114.185,
                          );
                  }
                },
              ),
            ),
          ),
        );
        await tester.pump();

        // (a) Both unset show 點擊設定.
        expect(find.text('點擊設定'), findsNWidgets(2));
        expect(find.byKey(const Key('favourites_home_edit_button')), findsNothing);
        expect(find.byKey(const Key('favourites_work_edit_button')), findsNothing);

        // (b) Tap unset 屋企 -> pick & persist (cleaned name without [CTB]).
        await tester.tap(find.byKey(const Key('favourites_home_card')));
        await tester.pumpAndSettle();
        expect(prefs.homeStop?.stopUid, 'KMB:HOME_1');
        expect(find.text('中環碼頭'), findsOneWidget);
        expect(find.text('點擊設定'), findsOneWidget);

        // (b) Tap unset 公司 -> pick & persist.
        await tester.tap(find.byKey(const Key('favourites_work_card')));
        await tester.pumpAndSettle();
        expect(prefs.workStop?.stopUid, 'CTB:WORK_1');
        expect(find.text('金鐘'), findsOneWidget);
        expect(find.text('點擊設定'), findsNothing);

        // (c) Tap set cards -> launch journey planning to saved place.
        await tester.tap(find.byKey(const Key('favourites_home_card')));
        await tester.pump();
        expect(planned.last.stopUid, 'KMB:HOME_1');

        await tester.tap(find.byKey(const Key('favourites_work_card')));
        await tester.pump();
        expect(planned.last.stopUid, 'CTB:WORK_1');

        // (d) Explicit edit buttons update persisted Home & Work and display name.
        await tester.tap(find.byKey(const Key('favourites_home_edit_button')));
        await tester.pumpAndSettle();
        expect(prefs.homeStop?.stopUid, 'KMB:HOME_2');
        expect(find.text('灣仔'), findsOneWidget);

        await tester.tap(find.byKey(const Key('favourites_work_edit_button')));
        await tester.pumpAndSettle();
        expect(prefs.workStop?.stopUid, 'CTB:WORK_2');
        expect(find.text('銅鑼灣'), findsOneWidget);
      },
    );
  });
}
