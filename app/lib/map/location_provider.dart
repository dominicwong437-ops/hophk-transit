// Foreground-only, permission-gated location provider abstraction (T15).
//
// Location is requested ONLY when the user explicitly taps the GPS button,
// stays strictly on-device, and falls back gracefully when denied/unavailable.

import 'package:geolocator/geolocator.dart';

enum LocationOutcomeStatus {
  granted,
  denied,
  deniedForever,
  serviceDisabled,
  error,
}

class LocationResult {
  const LocationResult({
    required this.status,
    this.lat,
    this.lon,
    this.message,
  });

  const LocationResult.granted({required double lat, required double lon})
    : this(status: LocationOutcomeStatus.granted, lat: lat, lon: lon);

  final LocationOutcomeStatus status;
  final double? lat;
  final double? lon;
  final String? message;

  bool get hasValidCoordinates =>
      status == LocationOutcomeStatus.granted &&
      lat != null &&
      lon != null &&
      lat!.isFinite &&
      lon!.isFinite &&
      lat! >= -90.0 &&
      lat! <= 90.0 &&
      lon! >= -180.0 &&
      lon! <= 180.0;
}

abstract interface class LocationProvider {
  /// Requests foreground permission (if not already granted) and fetches the
  /// current device position once. Never starts continuous/background tracking.
  Future<LocationResult> requestCurrentPosition();
}

class GeolocatorLocationProvider implements LocationProvider {
  const GeolocatorLocationProvider({
    this.timeout = const Duration(seconds: 8),
  });

  final Duration timeout;

  @override
  Future<LocationResult> requestCurrentPosition() async {
    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        return const LocationResult(
          status: LocationOutcomeStatus.serviceDisabled,
          message: 'Location services are turned off. Pan the map manually or recenter on Hong Kong.',
        );
      }

      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied) {
        return const LocationResult(
          status: LocationOutcomeStatus.denied,
          message: 'Location permission denied. Using Hong Kong centre instead.',
        );
      }
      if (permission == LocationPermission.deniedForever) {
        return const LocationResult(
          status: LocationOutcomeStatus.deniedForever,
          message: 'Location permission permanently denied. Enable it in system settings or pan manually.',
        );
      }

      final pos = await Geolocator.getCurrentPosition(
        locationSettings: LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: timeout,
        ),
      );
      if (!pos.latitude.isFinite || !pos.longitude.isFinite) {
        return const LocationResult(
          status: LocationOutcomeStatus.error,
          message: 'Received invalid GPS coordinates. Using manual map centre.',
        );
      }
      return LocationResult.granted(lat: pos.latitude, lon: pos.longitude);
    } catch (_) {
      return const LocationResult(
        status: LocationOutcomeStatus.error,
        message: 'Could not read current location. Using manual map centre.',
      );
    }
  }
}
