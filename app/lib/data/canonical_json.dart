import 'dart:convert';
import 'dart:typed_data';

/// Canonical UTF-8 JSON serializer matching Python's:
/// `json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")`
///
/// Excludes only the top-level `"signature"` field when signing/verifying manifests.
class CanonicalJson {
  CanonicalJson._();

  /// Returns canonical UTF-8 JSON bytes for [manifest] excluding only top-level `"signature"`.
  static Uint8List encodeManifestPayload(Map<String, dynamic> manifest) {
    final payload = <String, dynamic>{};
    for (final entry in manifest.entries) {
      if (entry.key == 'signature') continue;
      payload[entry.key] = entry.value;
    }
    return encodeBytes(payload);
  }

  /// Returns canonical UTF-8 JSON bytes for any JSON value.
  static Uint8List encodeBytes(Object? value) {
    return Uint8List.fromList(utf8.encode(encodeString(value)));
  }

  /// Returns canonical compact JSON string with recursively sorted object keys
  /// and unescaped non-ASCII UTF-8 characters (`ensure_ascii=False`).
  static String encodeString(Object? value) {
    final buf = StringBuffer();
    _writeValue(buf, value);
    return buf.toString();
  }

  static void _writeValue(StringBuffer buf, Object? value) {
    if (value == null) {
      buf.write('null');
      return;
    }
    if (value is bool) {
      buf.write(value ? 'true' : 'false');
      return;
    }
    if (value is int) {
      buf.write(value.toString());
      return;
    }
    if (value is double) {
      if (value.isNaN || value.isInfinite) {
        throw ArgumentError('Canonical JSON does not allow NaN or Infinity');
      }
      buf.write(value.toString());
      return;
    }
    if (value is String) {
      _writeString(buf, value);
      return;
    }
    if (value is List) {
      buf.write('[');
      for (var i = 0; i < value.length; i++) {
        if (i > 0) buf.write(',');
        _writeValue(buf, value[i]);
      }
      buf.write(']');
      return;
    }
    if (value is Map) {
      final keys = value.keys.map((k) {
        if (k is! String) {
          throw ArgumentError('Canonical JSON object keys must be strings');
        }
        return k;
      }).toList()..sort(_compareCodePoints);
      buf.write('{');
      for (var i = 0; i < keys.length; i++) {
        if (i > 0) buf.write(',');
        final k = keys[i];
        _writeString(buf, k);
        buf.write(':');
        _writeValue(buf, value[k]);
      }
      buf.write('}');
      return;
    }
    throw ArgumentError(
      'Unsupported JSON value type for canonical encoding: ${value.runtimeType}',
    );
  }

  static void _writeString(StringBuffer buf, String s) {
    buf.write('"');
    for (var i = 0; i < s.length; i++) {
      final cu = s.codeUnitAt(i);
      switch (cu) {
        case 0x22: // "
          buf.write(r'\"');
        case 0x5c: // \
          buf.write(r'\\');
        case 0x08: // \b
          buf.write(r'\b');
        case 0x0c: // \f
          buf.write(r'\f');
        case 0x0a: // \n
          buf.write(r'\n');
        case 0x0d: // \r
          buf.write(r'\r');
        case 0x09: // \t
          buf.write(r'\t');
        default:
          if (cu < 0x20) {
            buf.write(r'\u');
            buf.write(cu.toRadixString(16).padLeft(4, '0'));
          } else {
            buf.writeCharCode(cu);
          }
      }
    }
    buf.write('"');
  }

  /// Compare strings in Unicode code point order (matches Python 3 `str` ordering).
  static int _compareCodePoints(String a, String b) {
    final ra = a.runes.iterator;
    final rb = b.runes.iterator;
    while (true) {
      final hasA = ra.moveNext();
      final hasB = rb.moveNext();
      if (!hasA && !hasB) return 0;
      if (!hasA) return -1;
      if (!hasB) return 1;
      if (ra.current != rb.current) {
        return ra.current.compareTo(rb.current);
      }
    }
  }
}
