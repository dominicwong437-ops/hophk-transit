import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_common_ffi.dart';

import 'data/app_preferences.dart';
import 'data/database_manager.dart';
import 'data/models.dart';
import 'data/transit_repository.dart';
import 'data/update_manager.dart';
import 'disruptions/disruption_coordinator.dart';
import 'disruptions/typhoon_warning_service.dart';
import 'eta/eta_coordinator.dart';
import 'map/offline_map_manager.dart';
import 'map/offline_ped_graph_manager.dart';
import 'map/ped_route_service.dart';
import 'places/place_models.dart';
import 'places/place_search_service.dart';
import 'reminders/journey_reminder_service.dart';
import 'ui/favourites_placeholder_screen.dart';
import 'ui/home_map_first_screen.dart';
import 'ui/journey_planner_screen.dart';
import 'ui/route_search_screen.dart';
import 'ui/settings_screen.dart';
import 'ui/theme/hophk_theme.dart';
import 'ui/traffic_news_screen.dart';
import 'ui/widgets/glass_bottom_nav.dart';
import 'ui/widgets/ui_state_views.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  runApp(const HopHkApp());
}

class HopHkApp extends StatefulWidget {
  const HopHkApp({
    super.key,
    this.databaseManager,
    this.updateManager,
    this.etaCoordinator,
    this.placeSearchService,
    this.disruptionCoordinator,
    this.typhoonWarningService,
    this.preferencesController,
    this.permissionSource,
    this.offlineMapManager,
    this.offlinePedGraphManager,
  });

  final DatabaseManager? databaseManager;
  final UpdateManager? updateManager;
  final EtaCoordinator? etaCoordinator;
  final PlaceSearchService? placeSearchService;
  final DisruptionCoordinator? disruptionCoordinator;
  final TyphoonWarningService? typhoonWarningService;
  final AppPreferencesController? preferencesController;
  final NotificationPermissionSource? permissionSource;
  final OfflineMapManager? offlineMapManager;
  final OfflinePedGraphManager? offlinePedGraphManager;

  @override
  State<HopHkApp> createState() => _HopHkAppState();
}

class _HopHkAppState extends State<HopHkApp> with WidgetsBindingObserver {
  static const int _dbAutoCheckIntervalMs = 24 * 60 * 60 * 1000; // 24h
  static const int _geometryAutoCheckIntervalMs = 7 * 24 * 60 * 60 * 1000; // 7d

  late final DatabaseManager _dbManager;
  late final UpdateManager _updateManager;
  late final EtaCoordinator _etaCoordinator;
  late final PlaceSearchService _placeSearchService;
  late final DisruptionCoordinator _disruptionCoordinator;
  late final TyphoonWarningService _typhoonWarningService;
  late final AppPreferencesController _preferences;
  late final JourneyReminderController _reminderController;
  late final OfflineMapManager _offlineMapManager;
  late final OfflinePedGraphManager _offlinePedGraphManager;
  late final TransitRepository _repository;

  bool _ready = false;
  String? _bootError;
  bool _seedAutoUpdating = false;
  String? _seedAutoUpdateError;
  bool _geometryAutoUpdating = false;
  int _dbRevision = 0;
  int _selectedTab = 0;
  TransitStop? _plannerExternalOrigin;
  TransitStop? _plannerExternalDestination;
  PlaceResult? _plannerExternalOriginPlace;
  PlaceResult? _plannerExternalDestinationPlace;
  int _plannerExternalSeq = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _dbManager = widget.databaseManager ?? DatabaseManager();
    _updateManager =
        widget.updateManager ?? UpdateManager(databaseManager: _dbManager);
    _etaCoordinator = widget.etaCoordinator ?? EtaCoordinator();
    _placeSearchService = widget.placeSearchService ?? PlaceSearchService();
    _disruptionCoordinator =
        widget.disruptionCoordinator ?? DisruptionCoordinator();
    _typhoonWarningService =
        widget.typhoonWarningService ?? TyphoonWarningService();
    _preferences = widget.preferencesController ?? AppPreferencesController();
    _reminderController = JourneyReminderController(
      locationSource: const GeolocatorReminderLocationSource(),
      notifier: const PlatformReminderNotifier(),
      notificationsEnabledProvider: () => _preferences.notificationsEnabled,
    );
    _offlineMapManager = widget.offlineMapManager ?? OfflineMapManager();
    _offlinePedGraphManager =
        widget.offlinePedGraphManager ?? OfflinePedGraphManager();
    _repository = TransitRepository(_dbManager);
    _bootstrap();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (!_ready || !_preferences.autoUpdateData || !mounted) return;
    unawaited(_maybeRunPeriodicAutoUpdates());
  }

  Future<void> _maybeRunPeriodicAutoUpdates() async {
    if (!mounted || !_preferences.autoUpdateData) return;
    final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    final lastDb = _preferences.lastDbCheckMs;
    if (lastDb == null || (nowMs - lastDb) >= _dbAutoCheckIntervalMs) {
      unawaited(_runAutoUpdate(isFixture: false));
    }
    final lastGeo = _preferences.lastGeometryCheckMs;
    final pedMissing = !_offlinePedGraphManager.state.isReady;
    if (!_geometryAutoUpdating &&
        (pedMissing ||
            lastGeo == null ||
            (nowMs - lastGeo) >= _geometryAutoCheckIntervalMs)) {
      _geometryAutoUpdating = true;
      try {
        await _offlinePedGraphManager.checkAndUpdateIfNeeded(
          allowInitialDownload: true,
        );
        if (_offlinePedGraphManager.state.isReady) {
          unawaited(_offlinePedGraphManager.loadPathfinder());
        }
        if (_offlineMapManager.state.isReady) {
          await _offlineMapManager.checkAndUpdateIfNeeded();
        }
        await _preferences.recordGeometryCheckMs(
          DateTime.now().toUtc().millisecondsSinceEpoch,
        );
      } catch (_) {
        // Retry on next resume if network was unavailable.
      } finally {
        _geometryAutoUpdating = false;
      }
    }
  }

  void _openSettings(BuildContext shellContext) {
    Navigator.of(shellContext).push(
      MaterialPageRoute<void>(
        builder: (_) => SettingsScreen(
          permissionSource:
              widget.permissionSource ?? const PlatformReminderNotifier(),
          databaseManager: _dbManager,
          updateManager: _updateManager,
          offlineMapManager: _offlineMapManager,
          offlinePedGraphManager: _offlinePedGraphManager,
          reminderController: _reminderController,
          onDataUpdated: () async {
            if (mounted) {
              setState(() => _dbRevision++);
            }
          },
        ),
      ),
    );
  }

  Future<void> _bootstrap() async {
    try {
      await _preferences.load();
      if (!_dbManager.isInitialized) {
        await _dbManager.initialize();
      }
      // Configure persistent disk LRU cache for PedRouteService.shared (#16).
      unawaited(
        getApplicationSupportDirectory().then((dir) {
          PedRouteService.shared.configureCacheFile(
            File('${dir.path}${Platform.pathSeparator}ped_route_cache.json'),
          );
        }).catchError((_) {}),
      );
      if (widget.offlineMapManager == null) {
        unawaited(
          _offlineMapManager.initialize().then((_) {
            if (_preferences.autoUpdateData &&
                _offlineMapManager.state.isReady &&
                mounted) {
              unawaited(_offlineMapManager.checkAndUpdateIfNeeded());
            }
          }),
        );
      } else if (_preferences.autoUpdateData &&
          _offlineMapManager.state.isReady &&
          mounted) {
        unawaited(_offlineMapManager.checkAndUpdateIfNeeded());
      }
      if (widget.offlinePedGraphManager == null) {
        unawaited(
          _offlinePedGraphManager.initialize().then((_) {
            if (_offlinePedGraphManager.state.isReady) {
              unawaited(_offlinePedGraphManager.loadPathfinder());
            }
            if (_preferences.autoUpdateData && mounted) {
              unawaited(
                _offlinePedGraphManager
                    .checkAndUpdateIfNeeded(allowInitialDownload: true)
                    .then((_) {
                  if (_offlinePedGraphManager.state.isReady) {
                    unawaited(_offlinePedGraphManager.loadPathfinder());
                  }
                  unawaited(
                    _preferences.recordGeometryCheckMs(
                      DateTime.now().toUtc().millisecondsSinceEpoch,
                    ),
                  );
                }),
              );
            }
          }),
        );
      } else if (_preferences.autoUpdateData && mounted) {
        unawaited(
          _offlinePedGraphManager
              .checkAndUpdateIfNeeded(allowInitialDownload: true)
              .then((_) {
            if (_offlinePedGraphManager.state.isReady) {
              unawaited(_offlinePedGraphManager.loadPathfinder());
            }
            unawaited(
              _preferences.recordGeometryCheckMs(
                DateTime.now().toUtc().millisecondsSinceEpoch,
              ),
            );
          }),
        );
      }
      if (!mounted) return;
      setState(() => _ready = true);

      final isFixture = await _dbManager.isFixtureSeedActive();
      if (_preferences.autoUpdateData && mounted) {
        unawaited(_runAutoUpdate(isFixture: isFixture));
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _bootError = 'Failed to initialize transit database: $e');
    }
  }

  Future<void> _runSeedAutoUpdate() => _runAutoUpdate(isFixture: true);

  Future<void> _runAutoUpdate({required bool isFixture}) async {
    if (_seedAutoUpdating || !mounted) return;
    if (isFixture) {
      setState(() {
        _seedAutoUpdating = true;
        _seedAutoUpdateError = null;
      });
    }
    try {
      final res = await _updateManager.checkAndApplyUpdate();
      if (!mounted) return;
      if (res.isSuccess) {
        unawaited(
          _preferences.recordDbCheckMs(
            DateTime.now().toUtc().millisecondsSinceEpoch,
          ),
        );
        setState(() {
          if (isFixture) {
            _seedAutoUpdating = false;
            _seedAutoUpdateError = null;
          }
          if (res.status == UpdateStatus.updated) {
            _dbRevision++;
          }
        });
      } else if (isFixture) {
        setState(() {
          _seedAutoUpdating = false;
          _seedAutoUpdateError = res.message;
        });
      }
    } catch (e) {
      if (!mounted) return;
      if (isFixture) {
        setState(() {
          _seedAutoUpdating = false;
          _seedAutoUpdateError = '$e';
        });
      }
    }
  }

  void _setPlannerOrigin(TransitStop stop) {
    setState(() {
      _plannerExternalOrigin = stop;
      _plannerExternalOriginPlace = null;
      _plannerExternalDestination = null;
      _plannerExternalDestinationPlace = null;
      _plannerExternalSeq++;
      _selectedTab = 1;
    });
  }

  void _setPlannerDestination(TransitStop stop) {
    setState(() {
      _plannerExternalOrigin = null;
      _plannerExternalOriginPlace = null;
      _plannerExternalDestination = stop;
      _plannerExternalDestinationPlace = null;
      _plannerExternalSeq++;
      _selectedTab = 1;
    });
  }

  void _setPlannerOriginPlace(PlaceResult place) {
    setState(() {
      _plannerExternalOrigin = null;
      _plannerExternalOriginPlace = place;
      _plannerExternalDestination = null;
      _plannerExternalDestinationPlace = null;
      _plannerExternalSeq++;
      _selectedTab = 1;
    });
  }

  void _setPlannerDestinationPlace(PlaceResult place) {
    setState(() {
      _plannerExternalOrigin = null;
      _plannerExternalOriginPlace = null;
      _plannerExternalDestination = null;
      _plannerExternalDestinationPlace = place;
      _plannerExternalSeq++;
      _selectedTab = 1;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _reminderController.dispose();
    if (widget.preferencesController == null) _preferences.dispose();
    if (widget.disruptionCoordinator == null) _disruptionCoordinator.dispose();
    if (widget.placeSearchService == null) _placeSearchService.dispose();
    if (widget.updateManager == null) _updateManager.dispose();
    if (widget.offlineMapManager == null) _offlineMapManager.dispose();
    if (widget.offlinePedGraphManager == null) _offlinePedGraphManager.dispose();
    if (widget.etaCoordinator == null) _etaCoordinator.dispose();
    if (widget.databaseManager == null) _dbManager.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AppPreferencesScope(
      controller: _preferences,
      child: AnimatedBuilder(
        animation: _preferences,
        builder: (context, _) {
          final large = _preferences.largeTextMode;
          final prefScale = _preferences.fontScale;
          return MaterialApp(
            title: 'HopHK Transit',
            debugShowCheckedModeBanner: false,
            theme: large
                ? HopHkTheme.highContrastLightTheme()
                : HopHkTheme.lightTheme(),
            darkTheme: HopHkTheme.darkTheme(),
            themeMode: _preferences.themeMode,
            builder: (context, child) {
              if (child == null) return const SizedBox.shrink();
              if (!large && (prefScale - 1.0).abs() < 1e-6) return child;
              final mq = MediaQuery.of(context);
              final systemScale = mq.textScaler.scale(1.0);
              final minScale = large
                  ? AppPreferencesController.largeTextScaleFactor
                  : prefScale;
              final targetScale = systemScale > minScale ? systemScale : minScale;
              return MediaQuery(
                data: mq.copyWith(
                  textScaler: TextScaler.linear(targetScale),
                ),
                child: child,
              );
            },
            home: _bootError != null
          ? Builder(
              builder: (ctx) => Scaffold(
                backgroundColor: HopHkColors.of(ctx).surfaceBg,
                body: HopHkErrorView(
                  message: '未能初始化香港交通資料庫，請重試。',
                  onRetry: () {
                    setState(() => _bootError = null);
                    _bootstrap();
                  },
                ),
              ),
            )
          : !_ready
          ? Builder(
              builder: (ctx) => Scaffold(
                backgroundColor: HopHkColors.of(ctx).surfaceBg,
                body: const HopHkLoadingView(
                  message: '正在準備香港離線交通資料庫…',
                ),
              ),
            )
          : Builder(
              builder: (shellContext) => Scaffold(
                extendBody: true,
                body: Column(
                  children: [
                    if (_seedAutoUpdating)
                      SafeArea(
                        bottom: false,
                        child: Container(
                          key: const Key('seed_auto_update_banner'),
                          width: double.infinity,
                          color: const Color(0xFFE0F2FE),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          child: const Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '正在下載最新香港交通資料...',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFF075985),
                                ),
                              ),
                              SizedBox(height: 6),
                              LinearProgressIndicator(minHeight: 3),
                            ],
                          ),
                        ),
                      )
                    else if (_seedAutoUpdateError != null)
                      SafeArea(
                        bottom: false,
                        child: Container(
                          key: const Key('seed_auto_update_error_banner'),
                          width: double.infinity,
                          color: const Color(0xFFFEF3C7),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 6,
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.cloud_off_outlined,
                                size: 16,
                                color: Color(0xFF92400E),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  '目前使用範例資料，更新失敗：$_seedAutoUpdateError',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: Color(0xFF92400E),
                                  ),
                                ),
                              ),
                              TextButton(
                                key: const Key('seed_auto_update_retry_button'),
                                onPressed: _runSeedAutoUpdate,
                                child: const Text('重試'),
                              ),
                            ],
                          ),
                        ),
                      ),
                    Expanded(
                      child: IndexedStack(
                        index: _selectedTab,
                        children: [
                          HomeMapFirstScreen(
                            repository: _repository,
                            etaCoordinator: _etaCoordinator,
                            dbRevision: _dbRevision,
                            offlineMapManager: _offlineMapManager,
                            disruptionCoordinator: _disruptionCoordinator,
                            onSetPlannerOrigin: (s) {
                              _setPlannerOrigin(s);
                              Navigator.of(shellContext)
                                  .popUntil((r) => r.isFirst);
                            },
                            onSetPlannerDestination: (s) {
                              _setPlannerDestination(s);
                              Navigator.of(shellContext)
                                  .popUntil((r) => r.isFirst);
                            },
                            onOpenSearch: () {
                              final center = HomeMapFirstScreen.lastViewedCenter;
                              Navigator.of(shellContext).push(
                                MaterialPageRoute<void>(
                                  builder: (_) => RouteSearchScreen(
                                    databaseManager: _dbManager,
                                    repository: _repository,
                                    updateManager: _updateManager,
                                    etaCoordinator: _etaCoordinator,
                                    dbRevision: _dbRevision,
                                    offlineMapManager: _offlineMapManager,
                                    disruptionCoordinator: _disruptionCoordinator,
                                    userLat: center?.latitude,
                                    userLon: center?.longitude,
                                    permissionSource: widget.permissionSource ??
                                        const PlatformReminderNotifier(),
                                    onSetPlannerOrigin: (s) {
                                      _setPlannerOrigin(s);
                                      Navigator.of(shellContext)
                                          .popUntil((r) => r.isFirst);
                                    },
                                    onSetPlannerDestination: (s) {
                                      _setPlannerDestination(s);
                                      Navigator.of(shellContext)
                                          .popUntil((r) => r.isFirst);
                                    },
                                    onSetPlannerOriginPlace: (p) {
                                      _setPlannerOriginPlace(p);
                                      Navigator.of(shellContext)
                                          .popUntil((r) => r.isFirst);
                                    },
                                    onSetPlannerDestinationPlace: (p) {
                                      _setPlannerDestinationPlace(p);
                                      Navigator.of(shellContext)
                                          .popUntil((r) => r.isFirst);
                                    },
                                  ),
                                ),
                              );
                            },
                            onOpenSettings: () => _openSettings(shellContext),
                            onOpenOfflineMap: () => _openSettings(shellContext),
                          ),
                          JourneyPlannerScreen(
                            databaseManager: _dbManager,
                            repository: _repository,
                            etaCoordinator: _etaCoordinator,
                            placeSearchService: _placeSearchService,
                            disruptionCoordinator: _disruptionCoordinator,
                            typhoonWarningService: _typhoonWarningService,
                            reminderController: _reminderController,
                            externalOrigin: _plannerExternalOrigin,
                            externalDestination: _plannerExternalDestination,
                            externalOriginPlace: _plannerExternalOriginPlace,
                            externalDestinationPlace:
                                _plannerExternalDestinationPlace,
                            externalEndpointSeq: _plannerExternalSeq,
                            offlineMapManager: _offlineMapManager,
                            offlinePedGraphManager: _offlinePedGraphManager,
                            dbRevision: _dbRevision,
                            onOpenSettings: () => _openSettings(shellContext),
                          ),
                          TrafficNewsScreen(
                            disruptionCoordinator: _disruptionCoordinator,
                            onOpenSettings: () => _openSettings(shellContext),
                          ),
                          FavouritesTabScreen(
                            repository: _repository,
                            etaCoordinator: _etaCoordinator,
                            disruptionCoordinator: _disruptionCoordinator,
                            onOpenPlanner: () =>
                                setState(() => _selectedTab = 1),
                            onOpenSettings: () => _openSettings(shellContext),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                bottomNavigationBar: GlassBottomNav(
                  selectedIndex: _selectedTab,
                  onSelected: (i) => setState(() => _selectedTab = i),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
