import 'package:material_ui/material_ui.dart';

import '../data/app_preferences.dart';
import '../data/transit_repository.dart';
import '../eta/eta_coordinator.dart';
import 'route_detail_screen.dart';
import 'theme/hophk_theme.dart';
import 'widgets/operator_badge.dart';

/// Page 7: Favourites tab (`收藏`).
///
/// Layout locked by Doll (UI Stage 3):
/// - Side-by-side **屋企 (`點擊設定`)** & **公司 (`點擊設定`)** commute prompt cards
///   when unbound (showing the bound stop name when saved).
/// - Pinned routes & pinned stops with official HK operator/MTR color badges
///   and dot-only [ServiceStatusIndicator] (zero redundant status prose).
class FavouritesTabScreen extends StatelessWidget {
  const FavouritesTabScreen({
    super.key,
    required this.repository,
    required this.etaCoordinator,
    required this.onOpenPlanner,
  });

  final TransitRepository repository;
  final EtaCoordinator etaCoordinator;
  final VoidCallback onOpenPlanner;

  @override
  Widget build(BuildContext context) {
    final prefs = AppPreferencesScope.maybeOf(context);
    final favRoutes = prefs?.favouriteRoutes ?? const [];
    final favStops = prefs?.favouriteStops ?? const [];
    final homeStop = prefs?.homeStop;

    return Scaffold(
      appBar: AppBar(title: const Text('收藏')),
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
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 32),
              child: Center(
                child: Text(
                  '暫無收藏，點選路線或車站的星號即可加入',
                  style: TextStyle(
                    fontSize: 14,
                    color: HopHkTheme.textSecondary,
                  ),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          if (favRoutes.isNotEmpty) ...[
            const Text(
              '已收藏路線',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: HopHkTheme.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            for (final r in favRoutes)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Card(
                  key: Key('fav_route_${r.routeUid}'),
                  child: ListTile(
                    leading: OperatorRouteBadge(
                      operatorCode: r.operatorCode,
                      routeCode: r.routeCode,
                      compact: true,
                    ),
                    title: Text(
                      r.destZh.isNotEmpty ? '往 ${r.destZh}' : '往 ${r.destEn}',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    trailing: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ServiceStatusIndicator(tone: ServiceStatusTone.normal),
                        SizedBox(width: 6),
                        Text(
                          '班次',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: HopHkTheme.textSecondary,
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
          ],
          if (favStops.isNotEmpty) ...[
            const SizedBox(height: 12),
            const Text(
              '已收藏車站',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: HopHkTheme.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            for (final s in favStops)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Card(
                  key: Key('fav_stop_${s.stopUid}'),
                  child: ListTile(
                    leading: CircleAvatar(
                      radius: 16,
                      backgroundColor: HopHkTheme.operatorColor(s.operatorCode),
                      child: const Icon(
                        Icons.directions_bus_outlined,
                        size: 16,
                        color: Colors.white,
                      ),
                    ),
                    title: Text(
                      s.nameZh.isNotEmpty ? s.nameZh : s.nameEn,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      s.operatorCode,
                      style: const TextStyle(
                        fontSize: 12,
                        color: HopHkTheme.textSecondary,
                      ),
                    ),
                    trailing: const ServiceStatusIndicator(
                      tone: ServiceStatusTone.normal,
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
    return Card(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              Icon(icon, color: HopHkTheme.primaryInk),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: HopHkTheme.textPrimary,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        color: HopHkTheme.textSecondary,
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
