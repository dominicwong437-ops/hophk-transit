import 'package:material_ui/material_ui.dart';

import '../theme/hophk_theme.dart';

/// Shared loading state view using written Traditional Chinese and [HopHkColors].
class HopHkLoadingView extends StatelessWidget {
  const HopHkLoadingView({
    super.key,
    this.message,
  });

  final String? message;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final label = message ?? '載入中…';
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(HopHkTheme.space24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(
                strokeWidth: 2.5,
                color: colors.accentTeal,
              ),
            ),
            const SizedBox(height: HopHkTheme.space12),
            Text(
              label,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: colors.textSecondary,
                  ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Shared empty state view using written Traditional Chinese and [HopHkColors].
class HopHkEmptyView extends StatelessWidget {
  const HopHkEmptyView({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.action,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(HopHkTheme.space24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 40,
              color: colors.textMuted,
            ),
            const SizedBox(height: HopHkTheme.space12),
            Text(
              title,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(
                color: colors.textPrimary,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (subtitle != null && subtitle!.isNotEmpty) ...[
              const SizedBox(height: HopHkTheme.space8),
              Text(
                subtitle!,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colors.textSecondary,
                ),
              ),
            ],
            if (action != null) ...[
              const SizedBox(height: HopHkTheme.space16),
              action!,
            ],
          ],
        ),
      ),
    );
  }
}

/// Shared error state view using written Traditional Chinese and [HopHkColors].
class HopHkErrorView extends StatelessWidget {
  const HopHkErrorView({
    super.key,
    required this.message,
    this.onRetry,
    this.retryLabel = '重試',
  });

  final String message;
  final VoidCallback? onRetry;
  final String retryLabel;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(HopHkTheme.space24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(
                horizontal: HopHkTheme.space16,
                vertical: HopHkTheme.space12,
              ),
              decoration: BoxDecoration(
                color: colors.dangerBg,
                borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
                border: Border.all(
                  color: colors.dangerFg.withValues(alpha: 0.25),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.error_outline_rounded,
                    size: 20,
                    color: colors.dangerFg,
                  ),
                  const SizedBox(width: HopHkTheme.space8),
                  Flexible(
                    child: Text(
                      message,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: colors.dangerFg,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (onRetry != null) ...[
              const SizedBox(height: HopHkTheme.space16),
              OutlinedButton.icon(
                onPressed: onRetry,
                icon: Icon(Icons.refresh_rounded, color: colors.accentTeal),
                label: Text(
                  retryLabel,
                  style: TextStyle(
                    color: colors.accentTeal,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                style: OutlinedButton.styleFrom(
                  side: BorderSide(color: colors.accentTeal),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(HopHkTheme.radiusChip),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Notice strictly for unverified or absent datasets (e.g. live `bbi_rule == 0`).
///
/// Never claims 「沒有優惠」 when the underlying dataset is unverified or absent.
class HopHkUnverifiedDataNotice extends StatelessWidget {
  const HopHkUnverifiedDataNotice({
    super.key,
    this.message = '暫未有已核實資料',
  });

  final String message;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: HopHkTheme.space12,
        vertical: HopHkTheme.space12,
      ),
      decoration: BoxDecoration(
        color: colors.etaStaleBg,
        borderRadius: BorderRadius.circular(HopHkTheme.radiusChip),
        border: Border.all(color: colors.cardBorder),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.info_outline_rounded,
            size: 18,
            color: colors.textMuted,
          ),
          const SizedBox(width: HopHkTheme.space8),
          Expanded(
            child: Text(
              message,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: colors.textSecondary,
                  ),
            ),
          ),
        ],
      ),
    );
  }
}
