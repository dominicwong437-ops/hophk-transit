import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Persisted UI accessibility preferences for HopHK Transit (T23).
///
/// Uses a lightweight JSON file in the app support directory (via existing
/// `path_provider`, zero extra dependencies) with safe in-memory fallback.
class AppPreferencesController extends ChangeNotifier {
  AppPreferencesController({
    bool initialLargeTextMode = false,
    Future<Directory> Function()? supportDirProvider,
  }) : _largeTextMode = initialLargeTextMode,
       _supportDirProvider = supportDirProvider ?? getApplicationSupportDirectory;

  static const String _fileName = 'app_preferences.json';
  static const double largeTextScaleFactor = 1.4;

  final Future<Directory> Function() _supportDirProvider;
  bool _largeTextMode;
  bool _loaded = false;

  bool get largeTextMode => _largeTextMode;
  bool get isLoaded => _loaded;

  Future<File?> _resolveFile() async {
    try {
      final dir = await _supportDirProvider();
      return File(p.join(dir.path, _fileName));
    } catch (_) {
      return null;
    }
  }

  Future<void> load() async {
    final file = await _resolveFile();
    if (file != null && file.existsSync()) {
      try {
        final decoded = jsonDecode(file.readAsStringSync());
        if (decoded is Map<String, dynamic>) {
          final v = decoded['largeTextMode'];
          if (v is bool) {
            _largeTextMode = v;
          }
        }
      } catch (_) {
        // Ignore corrupt prefs file and keep default.
      }
    }
    _loaded = true;
    notifyListeners();
  }

  Future<void> setLargeTextMode(bool enabled) async {
    if (_largeTextMode == enabled) return;
    _largeTextMode = enabled;
    notifyListeners();
    final file = await _resolveFile();
    if (file != null) {
      try {
        if (!file.parent.existsSync()) {
          file.parent.createSync(recursive: true);
        }
        await file.writeAsString(
          jsonEncode({'largeTextMode': _largeTextMode}),
          flush: true,
        );
      } catch (_) {
        // Keep in-memory state even if persistence fails.
      }
    }
  }

  Future<void> toggleLargeTextMode() => setLargeTextMode(!_largeTextMode);
}

/// Inherited notifier exposing [AppPreferencesController] across screens.
class AppPreferencesScope extends InheritedNotifier<AppPreferencesController> {
  const AppPreferencesScope({
    super.key,
    required AppPreferencesController controller,
    required super.child,
  }) : super(notifier: controller);

  static AppPreferencesController? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<AppPreferencesScope>()
        ?.notifier;
  }
}
