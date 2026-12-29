// Pure-Dart parser for Transport Department Special Traffic News XML (T17).
//
// Supports:
// - Primary: v2 XML (`https://www.td.gov.hk/{en,tc}/special_news/trafficnews.xml`,
//   dataset `hk-td-tis_19-special-traffic-news-v2`) with bilingual EN/CN elements.
// - Secondary fallback: v1 XML (`resource.data.one.gov.hk/td/en/specialtrafficnews.xml`).
//
// Safety rules:
// - Malformed XML fails safe to an empty list (never throws).
// - Cleared / re-opened / cancelled / archived / expired messages are ignored.
// - Deduplicates by feed incident ID (`INCIDENT_NUMBER` or `ID` / `msgID`), keeping newest state.
// - `observedAtUtc` = feed timestamp (parsed as HKT +08:00) else [fetchedAtUtc].
// - `expiresAtUtc` = min(feed expiry if any, observedAtUtc + TTL: 15m rail / 90m road).
// - Conservative severity: `delayed` default; `suspended` ONLY on explicit suspension /
//   full-closure phrasing (NEVER from `isdelay` or partial lane closures).
// - Road corridor mapping strictly matches the 7 IDs in `defaultHkCongestionCorridors`.
// - Rail line mapping strictly matches `{TWL, ISL, KTL, TKL, TCL, AEL, DRL, EAL, SIL, TML}`.
// - Unmapped incidents remain banner-only (`corridorId == null && routeCode == null`).

import 'package:xml/xml.dart';

import '../routing/disruption_overlay.dart';
import 'disruption_models.dart';

class TdTrafficNewsParser {
  TdTrafficNewsParser._();

  static const Duration railTtl = Duration(minutes: 15);
  static const Duration roadTtl = Duration(minutes: 90);
  static const Duration specialArrangementTtl = Duration(hours: 24);
  static const int defaultRoadDelayPenaltySec = 420;
  static const int defaultRailDelayPenaltySec = 300;

  static const List<(String id, List<String> patterns)> _corridorPatterns = [
    (
      'CHT',
      [
        'cross-harbour tunnel',
        'cross harbour tunnel',
        'hung hom tunnel',
        '紅磡海底隧道',
        '海底隧道',
        '紅隧',
      ],
    ),
    (
      'EHT',
      [
        'eastern harbour crossing',
        'eastern harbour tunnel',
        '東區海底隧道',
        '東隧',
      ],
    ),
    (
      'LRT_TUN',
      [
        'lion rock tunnel',
        '獅子山隧道',
        '獅隧',
      ],
    ),
    (
      'TCT',
      [
        "tate's cairn tunnel",
        'tates cairn tunnel',
        '大老山隧道',
        '大老山',
      ],
    ),
    (
      'TMR',
      [
        'tuen mun road',
        '屯門公路',
      ],
    ),
    (
      'ABT',
      [
        'aberdeen tunnel',
        '香港仔隧道',
      ],
    ),
    (
      'KTB',
      [
        'kwun tong bypass',
        '觀塘繞道',
      ],
    ),
  ];

  static const List<(String operatorCode, String routeCode, List<String> patterns)>
      _railLinePatterns = [
    ('MTR', 'TWL', ['tsuen wan line', '荃灣綫', '荃灣線']),
    ('MTR', 'ISL', ['island line', '港島綫', '港島線']),
    ('MTR', 'KTL', ['kwun tong line', '觀塘綫', '觀塘線']),
    ('MTR', 'TKL', ['tseung kwan o line', '將軍澳綫', '將軍澳線']),
    ('MTR', 'TCL', ['tung chung line', '東涌綫', '東涌線']),
    ('AEL', 'AEL', ['airport express', '機場快綫', '機場快線']),
    ('MTR', 'DRL', ['disneyland resort line', '迪士尼綫', '迪士尼線']),
    ('MTR', 'EAL', ['east rail line', '東鐵綫', '東鐵線']),
    ('MTR', 'SIL', ['south island line', '南港島綫', '南港島線']),
    ('MTR', 'TML', ['tuen ma line', '屯馬綫', '屯馬線']),
  ];

  static const List<String> _clearedStatusTokens = [
    'cleared',
    're-opened',
    'reopened',
    'cancelled',
    'canceled',
    'archived',
    'completed',
    'closed incident',
    'normal',
    '已解封',
    '已重開',
    '已取消',
    '已完成',
    '回復正常',
    '恢復正常',
  ];

  static const List<String> _clearedContentPhrases = [
    'is re-opened to all traffic',
    'are re-opened to all traffic',
    'has been re-opened',
    'have been re-opened',
    'service has resumed',
    'services have resumed',
    'returned to normal',
    'has cleared',
    '現已解封',
    '現已重開',
    '回復正常',
    '已恢復正常',
  ];

  static const List<String> _suspensionPhrases = [
    'service suspended',
    'services suspended',
    'train service suspended',
    'is suspended',
    'are suspended',
    'full closure',
    'all lanes closed',
    'closed to all traffic in both directions',
    '暫停服務',
    '服務暫停',
    '列車服務暫停',
    '全線封閉',
    '全綫封閉',
  ];

  /// Builds a conservative `delayed` incident from an existing `mtr_next_train`
  /// `isdelay == 'Y'` signal. NEVER emits `suspended` from `isdelay` alone.
  static TrafficIncident? fromMtrDelaySignal({
    required String lineCode,
    required String operatorCode,
    required bool isDelay,
    required DateTime observedAtUtc,
    int delayPenaltySec = defaultRailDelayPenaltySec,
  }) {
    if (!isDelay) return null;
    final normLine = lineCode.trim().toUpperCase();
    const validLines = {
      'TWL',
      'ISL',
      'KTL',
      'TKL',
      'TCL',
      'AEL',
      'DRL',
      'EAL',
      'SIL',
      'TML',
    };
    if (!validLines.contains(normLine)) return null;
    final obs = observedAtUtc.toUtc();
    final op = operatorCode.trim().toUpperCase() == 'AEL' ? 'AEL' : 'MTR';
    return TrafficIncident(
      id: 'mtr_eta_delay:$normLine',
      titleEn: '$op $normLine delayed (Next Train signal)',
      titleCn: '$op $normLine 列車服務延誤',
      contentEn: 'Reported via MTR Next Train isdelay flag.',
      contentCn: '由港鐵 Next Train isdelay 訊號回報。',
      statusEn: 'DELAYED',
      statusCn: '延誤',
      observedAtUtc: obs,
      expiresAtUtc: obs.add(railTtl),
      severity: DisruptionSeverity.delayed,
      isRail: true,
      isCleared: false,
      operatorCode: op,
      routeCode: normLine,
      delayPenaltySec: delayPenaltySec,
      sourceId: 'mtr_next_train',
    );
  }

  /// Parses TD Special Traffic News XML (v2 or v1), deduplicates by incident ID,
  /// filters cleared/expired entries, and returns only active incidents at [nowUtc].
  static List<TrafficIncident> parseXml(
    String xmlBody, {
    required DateTime fetchedAtUtc,
    DateTime? nowUtc,
    String sourceId = 'td_special_traffic_news_v2_en',
  }) {
    if (xmlBody.trim().isEmpty) return const [];
    final XmlDocument doc;
    try {
      doc = XmlDocument.parse(xmlBody);
    } catch (_) {
      return const [];
    }

    final evalNow = (nowUtc ?? fetchedAtUtc).toUtc();
    final messageNodes = doc.descendants.whereType<XmlElement>().where(
          (e) => e.name.local == 'message',
        );

    final byId = <String, TrafficIncident>{};
    for (final node in messageNodes) {
      final parsed = _parseMessageNode(
        node,
        fetchedAtUtc: fetchedAtUtc.toUtc(),
        sourceId: sourceId,
      );
      if (parsed == null) continue;

      final prev = byId[parsed.id];
      if (prev == null ||
          parsed.observedAtUtc.isAfter(prev.observedAtUtc) ||
          (parsed.observedAtUtc.isAtSameMomentAs(prev.observedAtUtc) &&
              parsed.isCleared &&
              !prev.isCleared)) {
        byId[parsed.id] = parsed;
      }
    }

    final active = byId.values
        .where((i) => i.isActiveAt(evalNow))
        .toList(growable: false);
    active.sort((a, b) {
      final c = b.observedAtUtc.compareTo(a.observedAtUtc);
      if (c != 0) return c;
      return a.id.compareTo(b.id);
    });
    return active;
  }

  static TrafficIncident? _parseMessageNode(
    XmlElement node, {
    required DateTime fetchedAtUtc,
    required String sourceId,
  }) {
    String child(String name) {
      for (final el in node.children.whereType<XmlElement>()) {
        if (el.name.local == name) {
          return el.innerText.trim().replaceAll(RegExp(r'\s+'), ' ');
        }
      }
      return '';
    }

    final isV2 = child('INCIDENT_NUMBER').isNotEmpty ||
        child('CONTENT_EN').isNotEmpty ||
        child('ANNOUNCEMENT_DATE').isNotEmpty;

    final String id;
    final String headingEn;
    final String headingCn;
    final String detailEn;
    final String detailCn;
    final String locationEn;
    final String locationCn;
    final String directionEn;
    final String directionCn;
    final String statusEn;
    final String statusCn;
    final String contentEn;
    final String contentCn;
    final String dateRaw;
    final String expiryRaw;

    if (isV2) {
      final incNo = child('INCIDENT_NUMBER');
      final msgId = child('ID');
      id = incNo.isNotEmpty
          ? incNo
          : (msgId.isNotEmpty ? 'td:$msgId' : '');
      headingEn = child('INCIDENT_HEADING_EN');
      headingCn = child('INCIDENT_HEADING_CN');
      detailEn = child('INCIDENT_DETAIL_EN');
      detailCn = child('INCIDENT_DETAIL_CN');
      locationEn = child('LOCATION_EN');
      locationCn = child('LOCATION_CN');
      directionEn = child('DIRECTION_EN');
      directionCn = child('DIRECTION_CN');
      statusEn = child('INCIDENT_STATUS_EN');
      statusCn = child('INCIDENT_STATUS_CN');
      contentEn = child('CONTENT_EN');
      contentCn = child('CONTENT_CN');
      dateRaw = child('ANNOUNCEMENT_DATE');
      expiryRaw = child('EXPIRY_DATE');
    } else {
      // v1 XML fallback schema (`msgID`, `CurrentStatus`, `EngText`, `ChinText`, `ReferenceDate`).
      final incRef = child('IncidentRefNo');
      final msgId = child('msgID');
      id = incRef.isNotEmpty
          ? incRef
          : (msgId.isNotEmpty ? 'td_v1:$msgId' : '');
      headingEn = '';
      headingCn = '';
      detailEn = '';
      detailCn = '';
      locationEn = '';
      locationCn = '';
      directionEn = '';
      directionCn = '';
      statusEn = child('CurrentStatus');
      statusCn = '';
      contentEn = child('EngText');
      contentCn = child('ChinText');
      dateRaw = child('ReferenceDate');
      expiryRaw = '';
    }

    if (id.isEmpty && contentEn.isEmpty && contentCn.isEmpty) return null;
    final resolvedId = id.isNotEmpty
        ? id
        : 'td_hash:${(contentEn + contentCn).hashCode.abs()}';

    final observedAtUtc = parseHktTimestamp(dateRaw) ?? fetchedAtUtc;
    final combinedEn = '$headingEn $detailEn $locationEn $directionEn $contentEn'.toLowerCase();
    final combinedCn = '$headingCn $detailCn $locationCn $directionCn $contentCn';

    final railMatches = _matchAllRailLines(combinedEn, combinedCn);
    final railMatch = railMatches.isNotEmpty ? railMatches.first : null;
    final affectedRouteCodes =
        railMatches.map((m) => m.$2).toList(growable: false);
    final corridorId =
        railMatch == null ? _matchCorridor(combinedEn, combinedCn) : null;
    final isRail = railMatch != null;
    final severity = _classifySeverity(
      contentEn: combinedEn,
      contentCn: combinedCn,
      isRail: isRail,
    );
    final isSpecial = severity != DisruptionSeverity.suspended &&
        _isSpecialArrangement(combinedEn, combinedCn);

    final ttl = isSpecial
        ? specialArrangementTtl
        : (isRail ? railTtl : roadTtl);
    final ttlExpiry = observedAtUtc.add(ttl);
    final feedExpiry = parseHktTimestamp(expiryRaw);
    final expiresAtUtc = (feedExpiry != null && feedExpiry.isBefore(ttlExpiry))
        ? feedExpiry
        : ttlExpiry;

    final isCleared = _isClearedStatusOrContent(
      statusEn: statusEn,
      statusCn: statusCn,
      contentEn: contentEn,
      contentCn: contentCn,
    );

    final bound = _parseDirectionBound(
      directionEn: directionEn,
      directionCn: directionCn,
      contentEn: combinedEn,
      contentCn: combinedCn,
    );

    final titleEn = [
      if (detailEn.isNotEmpty) detailEn,
      if (locationEn.isNotEmpty) locationEn,
    ].join(' — ');
    final titleCn = [
      if (detailCn.isNotEmpty) detailCn,
      if (locationCn.isNotEmpty) locationCn,
    ].join(' — ');

    return TrafficIncident(
      id: resolvedId,
      titleEn: titleEn.isNotEmpty
          ? titleEn
          : (headingEn.isNotEmpty
              ? headingEn
              : (contentEn.isNotEmpty ? _truncate(contentEn, 72) : '')),
      titleCn: titleCn.isNotEmpty
          ? titleCn
          : (headingCn.isNotEmpty
              ? headingCn
              : (contentCn.isNotEmpty ? _truncate(contentCn, 40) : '')),
      contentEn: contentEn,
      contentCn: contentCn,
      statusEn: statusEn,
      statusCn: statusCn,
      observedAtUtc: observedAtUtc,
      expiresAtUtc: expiresAtUtc,
      severity: severity,
      isRail: isRail,
      isCleared: isCleared,
      locationEn: locationEn,
      locationCn: locationCn,
      directionEn: directionEn,
      directionCn: directionCn,
      corridorId: corridorId,
      operatorCode: railMatch?.$1,
      routeCode: railMatch?.$2,
      affectedRouteCodes: affectedRouteCodes,
      bound: bound,
      delayPenaltySec:
          isRail ? defaultRailDelayPenaltySec : defaultRoadDelayPenaltySec,
      isSpecialArrangement: isSpecial,
      sourceId: sourceId,
    );
  }

  static const List<String> _specialArrangementPhrases = [
    // Traditional Chinese
    '加強列車服務',
    '加強服務',
    '加密班次',
    '加開班次',
    '延長服務',
    '特別交通安排',
    '特別安排',
    '臨時調整',
    '作出調整',
    '特別服務',
    '通宵行駛',
    '通宵服務',
    // English
    'extra service',
    'additional train',
    'additional service',
    'enhance train service',
    'enhanced service',
    'strengthen service',
    'extended service',
    'overnight service',
    'special traffic arrangement',
    'special arrangement',
    'temporary adjustment',
    'service adjustment',
    'more frequent',
  ];

  static bool _isSpecialArrangement(String lowerEn, String cn) {
    for (final p in _specialArrangementPhrases) {
      if (lowerEn.contains(p) || cn.contains(p)) {
        return true;
      }
    }
    return false;
  }

  static List<(String, String)> _matchAllRailLines(String lowerEn, String cn) {
    final matches = <(String, String)>[];
    final seen = <String>{};

    final exclMatchCn = RegExp(r'不包括([^）)\n。]+)').firstMatch(cn);
    final exclCn = exclMatchCn?.group(1) ?? '';
    final exclMatchEn =
        RegExp(r'excluding\s+([^)\n.]+)', caseSensitive: false)
            .firstMatch(lowerEn);
    final exclEn = exclMatchEn?.group(1) ?? '';

    // 1. Always match explicitly named line(s) first. When a notice names
    //    specific line(s) (e.g. East Rail NYE extra service), special
    //    arrangement scope MUST apply strictly to those named line(s) only.
    for (final (op, line, patterns) in _railLinePatterns) {
      final isMatched =
          patterns.any((p) => lowerEn.contains(p) || cn.contains(p));
      final isExcluded =
          patterns.any((p) => exclCn.contains(p) || exclEn.contains(p));
      if (isMatched && !isExcluded && seen.add(line)) {
        matches.add((op, line));
      }
    }
    if (matches.isNotEmpty) {
      return matches;
    }

    // 2. Only when NO specific line is named, handle festive notices such as
    //    "多條本地鐵路綫（不包括機場快綫及迪士尼綫）".
    final allLocalLines = cn.contains('本地鐵路綫') ||
        cn.contains('本地鐵路線') ||
        cn.contains('多條鐵路綫') ||
        cn.contains('多條鐵路線') ||
        lowerEn.contains('local railway lines') ||
        lowerEn.contains('local rail lines');

    if (allLocalLines) {
      for (final (op, line, patterns) in _railLinePatterns) {
        final isExcluded =
            patterns.any((p) => exclCn.contains(p) || exclEn.contains(p));
        if (!isExcluded && seen.add(line)) {
          matches.add((op, line));
        }
      }
    }
    return matches;
  }

  static String? _matchCorridor(String lowerEn, String cn) {
    for (final (id, patterns) in _corridorPatterns) {
      for (final p in patterns) {
        if (lowerEn.contains(p) || cn.contains(p)) {
          return id;
        }
      }
    }
    return null;
  }

  static bool _isClearedStatusOrContent({
    required String statusEn,
    required String statusCn,
    required String contentEn,
    required String contentCn,
  }) {
    final stEn = statusEn.trim().toLowerCase();
    final stCn = statusCn.trim();
    for (final tok in _clearedStatusTokens) {
      if (stEn == tok || stEn.contains(tok) || stCn.contains(tok)) {
        return true;
      }
    }
    final cEn = contentEn.toLowerCase();
    for (final phrase in _clearedContentPhrases) {
      if (cEn.contains(phrase) || contentCn.contains(phrase)) {
        return true;
      }
    }
    return false;
  }

  static DisruptionSeverity _classifySeverity({
    required String contentEn,
    required String contentCn,
    required bool isRail,
  }) {
    // Guard against partial lane closures masquerading as full closure.
    if (contentEn.contains('part of the lanes') ||
        contentCn.contains('部份行車線') ||
        contentCn.contains('部分行車線')) {
      return DisruptionSeverity.delayed;
    }
    for (final phrase in _suspensionPhrases) {
      if (contentEn.contains(phrase) || contentCn.contains(phrase)) {
        return DisruptionSeverity.suspended;
      }
    }
    // Conservative default: delayed (never suspended from vague wording).
    return DisruptionSeverity.delayed;
  }

  static String? _parseDirectionBound({
    required String directionEn,
    required String directionCn,
    required String contentEn,
    required String contentCn,
  }) {
    final d = '${directionEn.toLowerCase()} $directionCn';
    if (d.contains('outbound') || d.contains('upbound') || d.contains('去程')) {
      return 'O';
    }
    if (d.contains('inbound') || d.contains('downbound') || d.contains('回程')) {
      return 'I';
    }
    if (contentEn.contains('both directions') ||
        contentEn.contains('both bounds') ||
        contentCn.contains('來回方向')) {
      return null;
    }
    return null;
  }

  /// Parses TD XML timestamps (ISO-like HKT `2026-12-26T22:05:00`, UTC ISO with `Z`,
  /// or v1 `2026/12/26 下午 08:52:13`) into UTC [DateTime].
  static DateTime? parseHktTimestamp(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return null;

    // 1. Standard ISO-8601 (if explicit offset/Z, trust it; else treat as HKT +08:00).
    final hasZone = s.endsWith('Z') ||
        s.endsWith('z') ||
        RegExp(r'[+-]\d{2}:\d{2}$').hasMatch(s);
    final isoParsed = DateTime.tryParse(s);
    if (isoParsed != null) {
      if (hasZone) return isoParsed.toUtc();
      return DateTime.utc(
        isoParsed.year,
        isoParsed.month,
        isoParsed.day,
        isoParsed.hour,
        isoParsed.minute,
        isoParsed.second,
      ).subtract(const Duration(hours: 8));
    }

    // 2. TD v1 format: `2026/12/26 下午 08:52:13` or `2026/12/26 上午 08:52:13`.
    final v1 = RegExp(
      r'^(\d{4})/(\d{1,2})/(\d{1,2})\s*(上午|下午|AM|PM)?\s*(\d{1,2}):(\d{2})(?::(\d{2}))?$',
      caseSensitive: false,
    ).firstMatch(s);
    if (v1 != null) {
      final y = int.parse(v1.group(1)!);
      final mo = int.parse(v1.group(2)!);
      final d = int.parse(v1.group(3)!);
      final ampm = (v1.group(4) ?? '').toUpperCase();
      var h = int.parse(v1.group(5)!);
      final mi = int.parse(v1.group(6)!);
      final sec = v1.group(7) != null ? int.parse(v1.group(7)!) : 0;
      if ((ampm == '下午' || ampm == 'PM') && h < 12) h += 12;
      if ((ampm == '上午' || ampm == 'AM') && h == 12) h = 0;
      return DateTime.utc(y, mo, d, h, mi, sec)
          .subtract(const Duration(hours: 8));
    }

    return null;
  }

  static String _truncate(String s, int maxLen) {
    if (s.length <= maxLen) return s;
    return '${s.substring(0, maxLen - 3)}...';
  }
}
