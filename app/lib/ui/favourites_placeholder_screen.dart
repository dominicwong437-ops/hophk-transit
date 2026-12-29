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
  });

  final TransitRepository repository;
  final EtaCoordinator etaCoordinator;
  final VoidCallback onOpenPlanner;
  final VoidCallback? onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final prefs = AppPreferencesScope.maybeOf(context);
    final favRoutes = prefs?.favouriteRoutes ?? const [];
    final favStops = prefs?.favouriteStops ?? const [];
    final homeStop = prefs?.homeStop;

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
                  icon: Icons.home_outlined,
                  title: '屋企',
                  subtitle: homeStop != null
                      ? (homeStop.nameZh.isNotEmpty
                          ? homeStop.nameZh
                          : homeStop.nameEn)
                      : '點擊設定',
                  onTap: onOpenPlanner,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _CommutePromptCard(
                  key: const Key('favourites_work_card'),
                  icon: Icons.work_outline_rounded,
                  title: '公司',
                  subtitle: '點擊設定',
                  onTap: onOpenPlanner,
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
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    return Material(
      color: colors.cardSurface,
      borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
            border: Border.all(color: colors.cardBorder),
          ),
          child: Row(
            children: [
              Icon(icon, color: colors.accentTeal),
              const SizedBox(width: 10),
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
            ],
          ),
        ),
      ),
    );
  }
}
