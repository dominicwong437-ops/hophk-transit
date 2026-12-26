import 'package:material_ui/material_ui.dart';

import '../../eta/eta_models.dart';

/// Explicit visual label for ETA status: Live, Scheduled, Stale, Static Only, No Service, Error.
class EtaStatusChip extends StatelessWidget {
  const EtaStatusChip({super.key, required this.status, this.labelOverride});

  final EtaStatus status;
  final String? labelOverride;

  @override
  Widget build(BuildContext context) {
    final (label, bg, fg, icon) = switch (status) {
      EtaStatus.live => (
        'Live',
        const Color(0xFFDCFCE7),
        const Color(0xFF166534),
        Icons.sensors,
      ),
      EtaStatus.scheduled => (
        'Scheduled',
        const Color(0xFFFEF3C7),
        const Color(0xFF92400E),
        Icons.schedule,
      ),
      EtaStatus.stale => (
        'Stale',
        const Color(0xFFFFEDD5),
        const Color(0xFF9A3412),
        Icons.warning_amber_rounded,
      ),
      EtaStatus.staticOnly => (
        'Static Only',
        const Color(0xFFE2E8F0),
        const Color(0xFF334155),
        Icons.calendar_today_outlined,
      ),
      EtaStatus.noService => (
        'No Service',
        const Color(0xFFF1F5F9),
        const Color(0xFF475569),
        Icons.nights_stay_outlined,
      ),
      EtaStatus.error => (
        'Error',
        const Color(0xFFFEE2E2),
        const Color(0xFF991B1B),
        Icons.error_outline,
      ),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: fg),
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
