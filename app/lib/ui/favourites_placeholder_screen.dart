import 'package:material_ui/material_ui.dart';

import '../data/app_preferences.dart';
import '../data/transit_repository.dart';
import '../eta/eta_coordinator.dart';
import 'route_detail_screen.dart';
import 'theme/hophk_theme.dart';
import 'timeline_formatters.dart';
import 'widgets/operator_badge.dart';
import 'widgets/ui_state_views.dart';

/// Page 7: Favourites tab (`收藏`).
///
/// Layout locked by Doll (UI Stage 3 + UI-ALL-5):
/// - Side-by-side **屋企 (`點擊設定`)** & **公司 (`點擊設定`)** commute prompt cards
///   when unbound (showing the bound stop name when saved).
/// - Pinned routes & pinned stops with official HK operator/MTR color badges
///   and dot-only [ServiceStatusIndicator] (zero redundant status prose).
/// - Full Light & Dark Mode via [HopHkColors.of].
class FavouritesTabScreen extends StatelessWidget {
  const FavouritesTabScreen({
    super.key,
    required this.repository,
    required this.etaCoordinator,
    required this.onOpenPlanner,
    this.onOpenSettings,
    this.onPlanToSavedPlace,
    this.onPickCommutePlace,
  });

  final TransitRepository repository;
  final EtaCoordinator etaCoordinator;
  final VoidCallback onOpenPlanner;
  final VoidCallback? onOpenSettings;
  final ValueChanged<FavouriteStop>? onPlanToSavedPlace;
  final Future<FavouriteStop?> Function(BuildContext context, String slotTitle)?
      onPickCommutePlace;

  String _cleanStopName(FavouriteStop stop) {
    final raw = stop.nameZh.isNotEmpty ? stop.nameZh : stop.nameEn;
    return stripConcessionParenthetical(raw);
  }

  Future<void> _pickAndSave(
    BuildContext context, {
    required String slotTitle,
    required bool isHome,
  }) async {
    final prefs = AppPreferencesScope.maybeOf(context);
    FavouriteStop? picked;
    if (onPickCommutePlace != null) {
      picked = await onPickCommutePlace!(context, slotTitle);
    } else {
      picked = await _showSimpleStopPicker(context, slotTitle);
    }
    if (picked == null || prefs == null) return;
    if (isHome) {
      await prefs.setHomeStop(picked);
    } else {
      await prefs.setWorkStop(picked);
    }
  }

  Future<FavouriteStop?> _showSimpleStopPicker(
    BuildContext context,
    String slotTitle,
  ) {
    return showModalBottomSheet<FavouriteStop>(
      context: context,
      isScrollControlled: true,
      builder: (sheetCtx) {
        final colors = HopHkColors.of(sheetCtx);
        var query = '';
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return SafeArea(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  16,
                  16,
                  16,
                  MediaQuery.viewInsetsOf(ctx).bottom + 16,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '設定$slotTitle地點',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: colors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      autofocus: true,
                      decoration: const InputDecoration(
                        hintText: '輸入車站或地點名稱',
                        prefixIcon: Icon(Icons.search_rounded),
                      ),
                      onChanged: (v) => setSheetState(() => query = v.trim()),
                    ),
                    const SizedBox(height: 10),
                    if (query.isNotEmpty)
                      FutureBuilder(
                        future: repository.searchStops(query: query, limit: 8),
                        builder: (ctx, snap) {
                          final stops = snap.data ?? const [];
                          if (stops.isEmpty) {
                            return Padding(
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              child: Text(
                                snap.connectionState == ConnectionState.waiting
                                    ? '搜尋中…'
                                    : '找不到相符車站',
                                style: TextStyle(color: colors.textSecondary),
                              ),
                            );
                          }
                          return Flexible(
                            child: ListView.builder(
                              shrinkWrap: true,
                              itemCount: stops.length,
                              itemBuilder: (ctx, i) {
                                final s = stops[i];
                                final label = stripConcessionParenthetical(
                                  s.nameZh.isNotEmpty ? s.nameZh : s.nameEn,
                                );
                                return ListTile(
                                  title: Text(label),
                                  onTap: () {
                                    Navigator.of(sheetCtx).pop(
                                      FavouriteStop(
                                        stopUid: s.stopUid,
                                        nameEn: s.nameEn,
                                        nameZh: s.nameZh,
                                        operatorCode: s.operatorCode,
                                        mode: s.mode,
                                        stopCode: s.stopCode,
                                        lat: s.lat,
                                        lon: s.lon,
                                      ),
                                    );
                                  },
                                );
                              },
                            ),
                          );
                        },
                      ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final prefs = AppPreferencesScope.maybeOf(context);
    final favRoutes = prefs?.favouriteRoutes ?? const [];
    final favStops = prefs?.favouriteStops ?? const [];
    final homeStop = prefs?.homeStop;
    final workStop = prefs?.workStop;

    return Scaffold(
      backgroundColor: colors.surfaceBg,
      appBar: AppBar(
        backgroundColor: colors.cardSurface,
        foregroundColor: colors.textPrimary,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        title: Text(
          '收藏',
          style: TextStyle(
            fontWeight: FontWeight.w700,
            color: colors.textPrimary,
          ),
        ),
        actions: [
          if (onOpenSettings != null)
            IconButton(
              key: const Key('favourites_settings_button'),
              tooltip: '設定',
              onPressed: onOpenSettings,
              icon: Icon(Icons.settings_outlined, color: colors.textSecondary),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 108),
        children: [
          Row(
            children: [
              Expanded(
                child: _CommutePromptCard(
                  key: const Key('favourites_home_card'),
                  editButtonKey: const Key('favourites_home_edit_button'),
                  icon: Icons.home_outlined,
                  title: '屋企',
                  subtitle: homeStop != null ? _cleanStopName(homeStop) : '點擊設定',
                  onTap: () {
                    if (homeStop == null) {
                      _pickAndSave(context, slotTitle: '屋企', isHome: true);
                    } else if (onPlanToSavedPlace != null) {
                      onPlanToSavedPlace!(homeStop);
                    } else {
                      onOpenPlanner();
                    }
                  },
                  onEdit: homeStop != null
                      ? () =>
                          _pickAndSave(context, slotTitle: '屋企', isHome: true)
                      : null,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _CommutePromptCard(
                  key: const Key('favourites_work_card'),
                  editButtonKey: const Key('favourites_work_edit_button'),
                  icon: Icons.work_outline_rounded,
                  title: '公司',
                  subtitle: workStop != null ? _cleanStopName(workStop) : '點擊設定',
                  onTap: () {
                    if (workStop == null) {
                      _pickAndSave(context, slotTitle: '公司', isHome: false);
                    } else if (onPlanToSavedPlace != null) {
                      onPlanToSavedPlace!(workStop);
                    } else {
                      onOpenPlanner();
                    }
                  },
                  onEdit: workStop != null
                      ? () =>
                          _pickAndSave(context, slotTitle: '公司', isHome: false)
                      : null,
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          if (favRoutes.isEmpty && favStops.isEmpty)
            const HopHkEmptyView(
              icon: Icons.star_outline_rounded,
              title: '暫無收藏',
              subtitle: '點選路線或車站的星號即可加入收藏',
            ),
          if (favRoutes.isNotEmpty) ...[
            Text(
              '已收藏路線',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: colors.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            for (final r in favRoutes)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Material(
                  key: Key('fav_route_${r.routeUid}'),
                  color: colors.cardSurface,
                  borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius:
                          BorderRadius.circular(HopHkTheme.radiusCard),
                      border: Border.all(color: colors.cardBorder),
                    ),
                    child: ListTile(
                      shape: RoundedRectangleBorder(
                        borderRadius:
                            BorderRadius.circular(HopHkTheme.radiusCard),
                      ),
                      leading: OperatorRouteBadge(
                        operatorCode: r.operatorCode,
                        routeCode: r.routeCode,
                        compact: true,
                      ),
                      title: Text(
                        '往 ${stripConcessionParenthetical(r.destZh.isNotEmpty ? r.destZh : r.destEn)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          color: colors.textPrimary,
                        ),
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const ServiceStatusIndicator(
                            tone: ServiceStatusTone.normal,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            '班次',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: colors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => RouteDetailScreen(
                            initialRouteUid: r.routeUid,
                            repository: repository,
                            etaCoordinator: etaCoordinator,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
          if (favStops.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              '已收藏車站',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: colors.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            for (final s in favStops)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Material(
                  key: Key('fav_stop_${s.stopUid}'),
                  color: colors.cardSurface,
                  borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius:
                          BorderRadius.circular(HopHkTheme.radiusCard),
                      border: Border.all(color: colors.cardBorder),
                    ),
                    child: ListTile(
                      shape: RoundedRectangleBorder(
                        borderRadius:
                            BorderRadius.circular(HopHkTheme.radiusCard),
                      ),
                      leading: CircleAvatar(
                        radius: 16,
                        backgroundColor:
                            HopHkTheme.operatorColor(s.operatorCode),
                        child: const Icon(
                          Icons.directions_bus_outlined,
                          size: 16,
                          color: Colors.white,
                        ),
                      ),
                      title: Text(
                        stripConcessionParenthetical(
                          s.nameZh.isNotEmpty ? s.nameZh : s.nameEn,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          color: colors.textPrimary,
                        ),
                      ),
                      subtitle: Text(
                        s.nameEn.isNotEmpty && s.nameEn != s.nameZh
                            ? stripConcessionParenthetical(s.nameEn)
                            : s.operatorCode,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.textSecondary,
                        ),
                      ),
                      trailing: const ServiceStatusIndicator(
                        tone: ServiceStatusTone.normal,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _CommutePromptCard extends StatelessWidget {
  const _CommutePromptCard({
    super.key,
    this.editButtonKey,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.onEdit,
  });

  final Key? editButtonKey;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final VoidCallback? onEdit;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    return Material(
      color: colors.cardSurface,
      borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
      child: InkWell(
        onTap: onTap,
        onLongPress: onEdit,
        borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 12, 6, 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
            border: Border.all(color: colors.cardBorder),
          ),
          child: Row(
            children: [
              Icon(icon, color: colors.accentTeal),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: colors.textPrimary,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: colors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              if (onEdit != null)
                IconButton(
                  key: editButtonKey,
                  tooltip: '更改地點',
                  iconSize: 16,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  onPressed: onEdit,
                  icon: Icon(
                    Icons.edit_outlined,
                    size: 16,
                    color: colors.textSecondary,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
