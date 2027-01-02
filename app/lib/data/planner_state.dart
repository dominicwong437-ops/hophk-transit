// Pure-Dart immutable planner persistence models and history store (Batch 2B, CSV #8).

class PlannerEndpoint {
  const PlannerEndpoint({
    required this.label,
    required this.lat,
    required this.lng,
    this.isGps = false,
    this.stopId,
  });

  final String label;
  final double lat;
  final double lng;
  final bool isGps;
  final String? stopId;

  String get displayLabel => isGps ? '目前位置' : label;

  String get dedupeKey {
    if (isGps) return 'GPS';
    final sid = stopId?.trim() ?? '';
    if (sid.isNotEmpty) return 'STOP:$sid';
    return 'PT:${lat.toStringAsFixed(4)},${lng.toStringAsFixed(4)}:$label';
  }

  Map<String, Object?> toJson() => {
        'label': label,
        'lat': lat,
        'lng': lng,
        'isGps': isGps,
        'stopId': stopId,
      };

  static PlannerEndpoint? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final label = raw['label'] is String ? (raw['label'] as String).trim() : '';
    final lat = raw['lat'];
    final lng = raw['lng'];
    if (lat is! num || lng is! num || !lat.isFinite || !lng.isFinite) {
      return null;
    }
    final isGps = raw['isGps'] == true;
    final stopId = raw['stopId'] is String && (raw['stopId'] as String).trim().isNotEmpty
        ? (raw['stopId'] as String).trim()
        : null;
    return PlannerEndpoint(
      label: isGps ? '目前位置' : label,
      lat: lat.toDouble(),
      lng: lng.toDouble(),
      isGps: isGps,
      stopId: stopId,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PlannerEndpoint &&
          label == other.label &&
          lat == other.lat &&
          lng == other.lng &&
          isGps == other.isGps &&
          stopId == other.stopId;

  @override
  int get hashCode => Object.hash(label, lat, lng, isGps, stopId);
}

class PlannerHistoryEntry {
  const PlannerHistoryEntry({
    required this.origin,
    required this.dest,
    required this.usedAtMs,
  });

  final PlannerEndpoint origin;
  final PlannerEndpoint dest;
  final int usedAtMs;

  String get odKey => '${origin.dedupeKey}=>${dest.dedupeKey}';

  Map<String, Object?> toJson() => {
        'origin': origin.toJson(),
        'dest': dest.toJson(),
        'usedAtMs': usedAtMs,
      };

  static PlannerHistoryEntry? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final origin = PlannerEndpoint.tryFromJson(raw['origin']);
    final dest = PlannerEndpoint.tryFromJson(raw['dest']);
    final usedAtMs = raw['usedAtMs'];
    if (origin == null || dest == null || usedAtMs is! int) return null;
    return PlannerHistoryEntry(origin: origin, dest: dest, usedAtMs: usedAtMs);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PlannerHistoryEntry &&
          origin == other.origin &&
          dest == other.dest &&
          usedAtMs == other.usedAtMs;

  @override
  int get hashCode => Object.hash(origin, dest, usedAtMs);
}

class PlannerSettings {
  const PlannerSettings({
    this.fareProfile = 'adult',
    this.departMode = 'now',
    this.rankingMode = 'recommended',
    this.allowedModes,
  });

  final String fareProfile;
  final String departMode;
  final String rankingMode;

  /// Null or empty means all transport modes are enabled (#12).
  final List<String>? allowedModes;

  PlannerSettings copyWith({
    String? fareProfile,
    String? departMode,
    String? rankingMode,
    List<String>? allowedModes,
  }) {
    return PlannerSettings(
      fareProfile: fareProfile ?? this.fareProfile,
      departMode: departMode ?? this.departMode,
      rankingMode: rankingMode ?? this.rankingMode,
      allowedModes: allowedModes ?? this.allowedModes,
    );
  }

  Map<String, Object?> toJson() => {
        'fareProfile': fareProfile,
        'departMode': departMode,
        'rankingMode': rankingMode,
        if (allowedModes != null) 'allowedModes': allowedModes,
      };

  factory PlannerSettings.fromJson(Map<Object?, Object?> raw) {
    List<String>? modes;
    final rawModes = raw['allowedModes'];
    if (rawModes is List) {
      final parsed = rawModes
          .whereType<String>()
          .map((s) => s.trim().toUpperCase())
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
      if (parsed.isNotEmpty) modes = parsed;
    }
    return PlannerSettings(
      fareProfile: raw['fareProfile'] is String ? raw['fareProfile'] as String : 'adult',
      departMode: raw['departMode'] is String ? raw['departMode'] as String : 'now',
      rankingMode: raw['rankingMode'] is String ? raw['rankingMode'] as String : 'recommended',
      allowedModes: modes,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! PlannerSettings) return false;
    if (fareProfile != other.fareProfile ||
        departMode != other.departMode ||
        rankingMode != other.rankingMode) {
      return false;
    }
    final a = allowedModes;
    final b = other.allowedModes;
    if (a == null && b == null) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
        fareProfile,
        departMode,
        rankingMode,
        allowedModes == null ? null : Object.hashAll(allowedModes!),
      );
}

class PlannerStateStore {
  static const int maxHistoryEntries = 10;

  PlannerEndpoint? _lastOrigin;
  PlannerEndpoint? _lastDest;
  String? _legacyOriginLabel;
  String? _legacyDestLabel;
  PlannerSettings _settings = const PlannerSettings();
  final List<PlannerHistoryEntry> _history = [];

  PlannerEndpoint? get lastOrigin => _lastOrigin;
  PlannerEndpoint? get lastDest => _lastDest;
  String? get originLabel => _lastOrigin?.displayLabel ?? _legacyOriginLabel;
  String? get destLabel => _lastDest?.displayLabel ?? _legacyDestLabel;
  PlannerSettings get settings => _settings;
  List<PlannerHistoryEntry> get history => List.unmodifiable(_history);

  void saveLastEndpoints(PlannerEndpoint? origin, PlannerEndpoint? dest) {
    _lastOrigin = origin;
    _lastDest = dest;
    _legacyOriginLabel = origin?.displayLabel;
    _legacyDestLabel = dest?.displayLabel;
  }

  void setLegacyLabels({String? originLabel, String? destLabel}) {
    _legacyOriginLabel = originLabel;
    _legacyDestLabel = destLabel;
    if (originLabel == null) _lastOrigin = null;
    if (destLabel == null) _lastDest = null;
  }

  void saveSettings(PlannerSettings next) {
    _settings = next;
  }

  void addHistory(PlannerEndpoint origin, PlannerEndpoint dest, {int? usedAtMs}) {
    final entry = PlannerHistoryEntry(
      origin: origin,
      dest: dest,
      usedAtMs: usedAtMs ?? DateTime.now().millisecondsSinceEpoch,
    );
    _history.removeWhere((e) => e.odKey == entry.odKey);
    _history.insert(0, entry);
    if (_history.length > maxHistoryEntries) {
      _history.removeRange(maxHistoryEntries, _history.length);
    }
  }

  void clearHistory() {
    _history.clear();
  }

  void resetDefaults() {
    _lastOrigin = null;
    _lastDest = null;
    _legacyOriginLabel = null;
    _legacyDestLabel = null;
    _settings = const PlannerSettings();
  }

  Map<String, Object?> toJson() => {
        'lastOrigin': _lastOrigin?.toJson(),
        'lastDest': _lastDest?.toJson(),
        'originLabel': originLabel,
        'destLabel': destLabel,
        'settings': _settings.toJson(),
        'history': _history.map((e) => e.toJson()).toList(growable: false),
      };

  void loadFromJson(Map<Object?, Object?> json) {
    _lastOrigin = PlannerEndpoint.tryFromJson(json['lastOrigin']);
    _lastDest = PlannerEndpoint.tryFromJson(json['lastDest']);
    _legacyOriginLabel = json['originLabel'] is String
        ? json['originLabel'] as String
        : _lastOrigin?.displayLabel;
    _legacyDestLabel = json['destLabel'] is String
        ? json['destLabel'] as String
        : _lastDest?.displayLabel;
    if (json['settings'] is Map) {
      _settings = PlannerSettings.fromJson(json['settings'] as Map);
    }
    _history.clear();
    final rawHist = json['history'];
    if (rawHist is List) {
      for (final item in rawHist) {
        final parsed = PlannerHistoryEntry.tryFromJson(item);
        if (parsed != null) {
          _history.add(parsed);
          if (_history.length >= maxHistoryEntries) break;
        }
      }
    }
  }
}
