import 'package:material_ui/material_ui.dart';

import '../theme.dart';

/// Compact operator + route code pill used across search, route detail, and ETA screens.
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

  @override
  Widget build(BuildContext context) {
    final bg = HopHkTheme.operatorColor(operatorCode);
    final fg = HopHkTheme.operatorForeground(operatorCode);
    final large = HopHkTheme.isLargeText(context);
    return Container(
      constraints: BoxConstraints(minWidth: compact ? 64 : 76),
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 8 : 10,
        vertical: compact ? 5 : 7,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            routeCode,
            maxLines: large ? null : 1,
            overflow: large ? null : TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: fg,
              fontWeight: FontWeight.w800,
              fontSize: compact ? 14 : 16,
              letterSpacing: -0.2,
            ),
          ),
          const SizedBox(height: 1),
          Text(
            operatorCode,
            maxLines: large ? null : 1,
            overflow: large ? null : TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: fg.withValues(alpha: 0.9),
              fontWeight: FontWeight.w600,
              fontSize: 10,
              letterSpacing: 0.3,
            ),
          ),
        ],
      ),
    );
  }
}
