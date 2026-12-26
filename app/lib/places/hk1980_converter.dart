// Pure-Dart HK1980 Grid (EPSG:2326) -> WGS84 (EPSG:4326) coordinate conversion (T16).
//
// Parameters & formula per Lands Department Hong Kong Survey & Mapping Office
// (Explanatory Notes on Geodetic Datums in Hong Kong):
// - Ellipsoid: International 1924 (Hayford) — a = 6378388.0 m, 1/f = 297.0
// - Projection: Transverse Mercator
//   * Origin latitude  φ0 = 22°18'43.68" N
//   * Origin longitude λ0 = 114°10'42.80" E
//   * False Northing   N0 = 819069.80 m
//   * False Easting    E0 = 836694.05 m
//   * Scale factor     k0 = 1.0
// - Datum shift (HK1980 Geodetic -> WGS84): Δφ = -5.5", Δλ = +8.8"
//
// Cross-checked against live DPO ALS dual-coord records (IFC Mall, Ocean Park,
// Harbour City / Prudential Tower, HK Cultural Centre): ~0.5m–1.2m accuracy.

import 'dart:math' as math;

class Hk1980Converter {
  Hk1980Converter._();

  static const double _a = 6378388.0;
  static const double _f = 1.0 / 297.0;
  static const double _e2 = 2.0 * _f - _f * _f;
  static const double _e4 = _e2 * _e2;
  static const double _e6 = _e4 * _e2;

  static const double _n0 = 819069.80;
  static const double _e0 = 836694.05;
  static const double _m0 = 1.0;

  static const double _phi0 = (22.0 + 18.0 / 60.0 + 43.68 / 3600.0) * math.pi / 180.0;
  static const double _lam0 = (114.0 + 10.0 / 60.0 + 42.80 / 3600.0) * math.pi / 180.0;

  static const double _a0 = 1.0 - _e2 / 4.0 - 3.0 * _e4 / 64.0 - 5.0 * _e6 / 256.0;
  static const double _a2 = (3.0 / 8.0) * (_e2 + _e4 / 4.0 + 15.0 * _e6 / 128.0);
  static const double _a4 = (15.0 / 256.0) * (_e4 + 3.0 * _e6 / 4.0);
  static const double _a6 = 35.0 * _e6 / 3072.0;

  static const double _datumShiftLatDeg = -5.5 / 3600.0;
  static const double _datumShiftLonDeg = 8.8 / 3600.0;

  /// Sanity bounding box covering Hong Kong SAR (Lantau to Sha Tau Kok / Sai Kung / Po Toi).
  static const double hkMinLat = 22.12;
  static const double hkMaxLat = 22.60;
  static const double hkMinLon = 113.80;
  static const double hkMaxLon = 114.48;

  /// Sanity bounds for HK1980 Grid metres.
  static const double hkMinNorthing = 795000.0;
  static const double hkMaxNorthing = 855000.0;
  static const double hkMinEasting = 795000.0;
  static const double hkMaxEasting = 875000.0;

  static double _meridionalArc(double phi) {
    return _a *
        (_a0 * phi -
            _a2 * math.sin(2.0 * phi) +
            _a4 * math.sin(4.0 * phi) -
            _a6 * math.sin(6.0 * phi));
  }

  /// Returns true if WGS84 ([lat], [lon]) is finite and inside Hong Kong sanity bounds.
  static bool isWithinHongKongBounds(double lat, double lon) {
    return lat.isFinite &&
        lon.isFinite &&
        lat >= hkMinLat &&
        lat <= hkMaxLat &&
        lon >= hkMinLon &&
        lon <= hkMaxLon;
  }

  /// Returns true if HK1980 Grid ([northing], [easting]) is finite and inside HK grid bounds.
  static bool isWithinHk1980Bounds(double northing, double easting) {
    return northing.isFinite &&
        easting.isFinite &&
        northing >= hkMinNorthing &&
        northing <= hkMaxNorthing &&
        easting >= hkMinEasting &&
        easting <= hkMaxEasting;
  }

  /// Converts HK1980 Grid ([northing] = `y`, [easting] = `x`) to WGS84 (`lat`, `lon`).
  ///
  /// Returns `null` if input coordinates are non-finite or outside HK bounds.
  static ({double lat, double lon})? toWgs84({
    required double northing,
    required double easting,
  }) {
    if (!isWithinHk1980Bounds(northing, easting)) return null;

    final mOrigin = _meridionalArc(_phi0);
    final mPrime = mOrigin + (northing - _n0) / _m0;

    // Footpoint latitude via Newton-Raphson iteration.
    var phiP = mPrime / (_a * _a0);
    for (var i = 0; i < 10; i++) {
      final fVal = _meridionalArc(phiP) - mPrime;
      final dfVal = _a *
          (_a0 -
              2.0 * _a2 * math.cos(2.0 * phiP) +
              4.0 * _a4 * math.cos(4.0 * phiP) -
              6.0 * _a6 * math.cos(6.0 * phiP));
      final delta = fVal / dfVal;
      phiP -= delta;
      if (delta.abs() < 1e-12) break;
    }

    final sinP = math.sin(phiP);
    final cosP = math.cos(phiP);
    final tanP = math.tan(phiP);
    final t2 = tanP * tanP;
    final oneMinusE2Sin2 = 1.0 - _e2 * sinP * sinP;
    final nuP = _a / math.sqrt(oneMinusE2Sin2);
    final rhoP = _a * (1.0 - _e2) / math.pow(oneMinusE2Sin2, 1.5);
    final psiP = nuP / rhoP;
    final dE = easting - _e0;
    final x = dE / (_m0 * nuP);
    final x2 = x * x;

    final phiHk = phiP -
        (tanP / (_m0 * rhoP)) * (dE * x / 2.0) +
        (tanP / (_m0 * rhoP)) *
            (dE * (x2 * x) / 24.0) *
            (-4.0 * psiP * psiP + 9.0 * psiP * (1.0 - t2) + 12.0 * t2);
    final lamHk = _lam0 +
        (x / cosP) -
        (x2 * x / (6.0 * cosP)) * (psiP + 2.0 * t2) +
        (x2 * x2 * x / (120.0 * cosP)) *
            (-4.0 * psiP * psiP * psiP * (1.0 - 6.0 * t2) +
                psiP * psiP * (9.0 - 68.0 * t2) +
                72.0 * psiP * t2 +
                24.0 * t2 * t2);

    final lat = phiHk * 180.0 / math.pi + _datumShiftLatDeg;
    final lon = lamHk * 180.0 / math.pi + _datumShiftLonDeg;
    if (!isWithinHongKongBounds(lat, lon)) return null;
    return (lat: lat, lon: lon);
  }
}
