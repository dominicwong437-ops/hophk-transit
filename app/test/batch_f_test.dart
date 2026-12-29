import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/map/offline_pmtiles_theme.dart';
import 'package:hophk_transit/places/smart_search_utils.dart';
import 'package:hophk_transit/ui/timeline_formatters.dart';

void main() {
  group('Batch F Item 1: Major buildings & housing estates POI labels', () {
    test('landmarks_pois_labels includes housing estates at minzoom 15 zh-Hant', () {
      final style = buildHopHkLightStyleJson();
      final layers =
          (style['layers'] as List<Object?>).cast<Map<String, Object?>>();
      final layer = layers.firstWhere((l) => l['id'] == 'landmarks_pois_labels');
      expect(layer['minzoom'] as int, lessThanOrEqualTo(15));
      final filter = layer['filter'] as List<Object>;
      for (final kind in [
        'mall',
        'building',
        'tower',
        'apartments',
        'residential',
        'housing',
        'estate',
        'commercial',
      ]) {
        expect(filter, contains(kind));
      }
      final layout = layer['layout'] as Map<String, Object?>;
      expect(layout['text-allow-overlap'], isFalse);
      expect(layout['text-rotation-alignment'], 'viewport');
      expect(layout['text-field'].toString(), contains('name:zh-Hant'));
      final paint = layer['paint'] as Map<String, Object?>;
      expect(paint['text-halo-blur'], 0);
    });
  });

  group('Batch F Item 4: Single concise stop name per row', () {
    test('strips operator prefix and collapses slash-duplicated stop names', () {
      final cleaned = simplifyTransitDisplayName(
        stripConcessionParenthetical('[CTB] 屯門站公共運輸交匯處 / 港鐵屯門站小巴'),
      );
      expect(cleaned, isNot(contains(' / ')));
      expect(cleaned, isNot(contains('[CTB]')));
      expect(cleaned, '屯門站');
    });
  });

  group('Batch F Item 5: Remove 自訂時間 · 預計候車約 from planner timeline', () {
    test('formatNextDeparturesLabel returns null for custom departure', () {
      final label = formatNextDeparturesLabel(
        isCustomDeparture: true,
        etaChecked: true,
        liveEtaMinutes: const [5, 10],
        minEtaMinutes: 2,
        estimatedWaitMinutes: 7,
      );
      expect(label, isNull);
    });
  });
}
