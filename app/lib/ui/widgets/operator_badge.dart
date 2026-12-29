import 'package:material_ui/material_ui.dart';

import '../theme/hophk_theme.dart';

/// Locked route badge rule (A9):
/// - Official operator color + mode icon + route code ONLY (NO operator abbreviations
///   like `KMB`, `CTB`, `GMB`, `TRAM`).
/// - MTR uses official line name + official line color (NO `港鐵` prefix).
class OperatorRouteBadge extends StatelessWidget {
  const OperatorRouteBadge({
    super.key,
    required this.operatorCode,
    required this.routeCode,
    this.compact = false,
  });

  final String operatorCode;
  final String routeCode;
  final bool compact;

  static IconData _modeIcon(String operatorCode) {
    switch (operatorCode.trim().toUpperCase()) {
      case 'MTR':
        return Icons.subway_rounded;
      case 'AEL':
        return Icons.flight_takeoff_rounded;
      case 'LRT':
        return Icons.tram_rounded;
      case 'TRAM':
        return Icons.directions_railway_rounded;
      case 'FERRY':
        return Icons.directions_boat_rounded;
      case 'GMB':
        return Icons.commute_rounded;
      case 'MTR_BUS':
      case 'LRTFEEDER':
        return Icons.airport_shuttle_rounded;
      default:
        return Icons.directions_bus_rounded;
    }
  }

  static String _mtrLineNameZh(String code) {
    switch (code.trim().toUpperCase()) {
      case 'TWL':
        return '荃灣綫';
      case 'KTL':
        return '觀塘綫';
      case 'ISL':
        return '港島綫';
      case 'TKL':
        return '將軍澳綫';
      case 'TML':
        return '屯馬綫';
      case 'EAL':
        return '東鐵綫';
      case 'TCL':
        return '東涌綫';
      case 'SIL':
        return '南港島綫';
      case 'DRL':
        return '迪士尼綫';
      case 'AEL':
        return '機場快綫';
      default:
        return code;
    }
  }

  @override
  Widget build(BuildContext context) {
    final op = operatorCode.trim().toUpperCase();
    final isMtr = op == 'MTR';
    final bg = isMtr
        ? HopHkTheme.mtrLineColor(routeCode)
        : HopHkTheme.operatorColor(operatorCode);
    final fg = bg.computeLuminance() > 0.5
        ? const Color(0xFF0F172A)
        : Colors.white;
    final large = HopHkTheme.isLargeText(context);
    final label = isMtr ? _mtrLineNameZh(routeCode) : routeCode;

    return Container(
      constraints: BoxConstraints(minWidth: compact ? 58 : 68),
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 8 : 10,
        vertical: compact ? 6 : 7,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            _modeIcon(operatorCode),
            color: fg,
            size: compact ? 14 : 16,
          ),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              maxLines: large ? null : 1,
              overflow: large ? null : TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: fg,
                fontWeight: FontWeight.w800,
                fontSize: compact ? 13 : 15,
                letterSpacing: -0.2,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
