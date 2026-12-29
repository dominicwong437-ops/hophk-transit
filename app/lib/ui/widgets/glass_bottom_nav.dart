import 'dart:ui';

import 'package:material_ui/material_ui.dart';

import '../theme/hophk_theme.dart';

/// Fixed 4-tab definition for the iOS 27 Liquid Glass floating capsule bar.
class GlassNavTab {
  const GlassNavTab({
    required this.label,
    required this.icon,
    required this.selectedIcon,
  });

  final String label;
  final IconData icon;
  final IconData selectedIcon;
}

/// Fixed 4-tab order locked by Doll (UI Stage 4): 搜尋, 規劃, 消息, 收藏.
const List<GlassNavTab> kHopHkGlassTabs = [
  GlassNavTab(
    label: '搜尋',
    icon: Icons.search_outlined,
    selectedIcon: Icons.search_rounded,
  ),
  GlassNavTab(
    label: '規劃',
    icon: Icons.directions_outlined,
    selectedIcon: Icons.directions_rounded,
  ),
  GlassNavTab(
    label: '消息',
    icon: Icons.campaign_outlined,
    selectedIcon: Icons.campaign_rounded,
  ),
  GlassNavTab(
    label: '收藏',
    icon: Icons.star_outline_rounded,
    selectedIcon: Icons.star_rounded,
  ),
];

/// iOS 27 Liquid Glass translucent floating capsule bottom navigation bar.
class GlassBottomNav extends StatelessWidget {
  const GlassBottomNav({
    super.key,
    required this.selectedIndex,
    required this.onSelected,
    this.tabs = kHopHkGlassTabs,
  });

  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final List<GlassNavTab> tabs;

  @override
  Widget build(BuildContext context) {
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final fillColor =
        isDark ? HopHkDarkTokens.glassFill : HopHkTheme.glassLightFill;
    final borderColor =
        isDark ? HopHkDarkTokens.glassBorder : HopHkTheme.glassLightBorder;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        0,
        16,
        safeBottom > 0 ? safeBottom + 4 : 12,
      ),
      child: Container(
        key: const Key('glass_bottom_nav'),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(32),
          boxShadow: const [
            BoxShadow(
              color: HopHkTheme.glassShadow,
              blurRadius: 24,
              offset: Offset(0, 8),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(32),
          child: BackdropFilter(
            filter: ImageFilter.blur(
              sigmaX: HopHkTheme.glassBlurSigma,
              sigmaY: HopHkTheme.glassBlurSigma,
            ),
            child: Container(
              constraints: const BoxConstraints(minHeight: 62),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
              decoration: BoxDecoration(
                color: fillColor,
                borderRadius: BorderRadius.circular(32),
                border: Border.all(
                  color: borderColor,
                  width: 1.1,
                ),
              ),
              child: Row(
                children: [
                  for (var i = 0; i < tabs.length; i++)
                    Expanded(
                      child: _GlassNavItem(
                        key: Key('glass_nav_tab_$i'),
                        tab: tabs[i],
                        selected: i == selectedIndex,
                        onTap: () => onSelected(i),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _GlassNavItem extends StatelessWidget {
  const _GlassNavItem({
    super.key,
    required this.tab,
    required this.selected,
    required this.onTap,
  });

  final GlassNavTab tab;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final colors = HopHkColors.of(context);
    final activeColor = colors.accentTeal;
    final inactiveColor = colors.textSecondary;
    final activePill = isDark
        ? colors.accentTeal.withValues(alpha: 0.20)
        : colors.accentTeal.withValues(alpha: 0.14);
    final color = selected ? activeColor : inactiveColor;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(26),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
          decoration: BoxDecoration(
            color: selected ? activePill : Colors.transparent,
            borderRadius: BorderRadius.circular(26),
            border: selected
                ? Border.all(
                    color: activeColor.withValues(alpha: isDark ? 0.45 : 0.28),
                    width: 0.9,
                  )
                : null,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                selected ? tab.selectedIcon : tab.icon,
                size: 22,
                color: color,
              ),
              const SizedBox(height: 2),
              Text(
                tab.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: color,
                  letterSpacing: 0.2,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
