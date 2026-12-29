import 'package:material_ui/material_ui.dart';

import '../../eta/eta_models.dart';
import '../theme/hophk_theme.dart';

/// Brightness-aware written Traditional Chinese label chip for ETA status.
class EtaStatusChip extends StatelessWidget {
  const EtaStatusChip({super.key, required this.status, this.labelOverride});

  final EtaStatus status;
  final String? labelOverride;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final (label, bg, fg, icon) = switch (status) {
      EtaStatus.live => (
          '即時',
          HopHkTheme.etaChipColorsOf(context, EtaTrustStyle.live).background,
          HopHkTheme.etaChipColorsOf(context, EtaTrustStyle.live).foreground,
          Icons.sensors,
        ),
      EtaStatus.scheduled => (
          '預定',
          HopHkTheme.etaChipColorsOf(context, EtaTrustStyle.scheduled)
              .background,
          HopHkTheme.etaChipColorsOf(context, EtaTrustStyle.scheduled)
              .foreground,
          Icons.schedule_rounded,
        ),
      EtaStatus.stale => (
          '資料較舊',
          HopHkTheme.etaChipColorsOf(context, EtaTrustStyle.stale).background,
          HopHkTheme.etaChipColorsOf(context, EtaTrustStyle.stale).foreground,
          Icons.warning_amber_rounded,
        ),
      EtaStatus.staticOnly => (
          '班次表',
          HopHkTheme.etaChipColorsOf(context, EtaTrustStyle.offline).background,
          HopHkTheme.etaChipColorsOf(context, EtaTrustStyle.offline).foreground,
          Icons.calendar_today_outlined,
        ),
      EtaStatus.noService => (
          '非服務時間',
          HopHkTheme.etaChipColorsOf(context, EtaTrustStyle.offline).background,
          HopHkTheme.etaChipColorsOf(context, EtaTrustStyle.offline).foreground,
          Icons.nights_stay_outlined,
        ),
      EtaStatus.error => (
          '未能取得',
          colors.dangerBg,
          colors.dangerFg,
          Icons.error_outline_rounded,
        ),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: fg),
          const SizedBox(width: 4),
          Text(
            labelOverride ?? label,
            style: TextStyle(
              color: fg,
              fontSize: 11,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}
