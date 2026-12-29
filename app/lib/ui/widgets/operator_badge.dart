import 'package:material_ui/material_ui.dart';

import '../theme/hophk_theme.dart';
import '../timeline_formatters.dart';

/// Distinct transit mode pictograms rendered via [CustomPainter] matching the
/// Doll-approved Route Search redesign (`ui-route-search-redesign.png`).
enum TransitModePictogram {
  doubleDeckerBus,
  minibus,
  mtrTrain,
  lrt,
  tram,
  ferry,
}

TransitModePictogram modePictogramForOperator(String operatorCode) {
  switch (operatorCode.trim().toUpperCase()) {
    case 'MTR':
    case 'AEL':
      return TransitModePictogram.mtrTrain;
    case 'LRT':
      return TransitModePictogram.lrt;
    case 'TRAM':
      return TransitModePictogram.tram;
    case 'FERRY':
      return TransitModePictogram.ferry;
    case 'GMB':
      return TransitModePictogram.minibus;
    default:
      return TransitModePictogram.doubleDeckerBus;
  }
}

/// Crisp vector pictogram widget for a transit mode (no generic Material icons).
class TransitModeIcon extends StatelessWidget {
  const TransitModeIcon({
    super.key,
    required this.mode,
    required this.color,
    this.size = 16,
  });

  final TransitModePictogram mode;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        key: Key('mode_pictogram_${mode.name}'),
        painter: _TransitModePainter(mode: mode, color: color),
      ),
    );
  }
}

class _TransitModePainter extends CustomPainter {
  const _TransitModePainter({required this.mode, required this.color});

  final TransitModePictogram mode;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final fill = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = w * 0.085
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;
    final cutout = Paint()
      ..color = const Color(0xFF000000)
      ..blendMode = BlendMode.clear
      ..isAntiAlias = true;

    canvas.saveLayer(Offset.zero & size, Paint());
    switch (mode) {
      case TransitModePictogram.doubleDeckerBus:
        // Side silhouette of a HK double-decker bus.
        final body = RRect.fromRectAndRadius(
          Rect.fromLTWH(w * 0.06, h * 0.12, w * 0.88, h * 0.66),
          Radius.circular(w * 0.10),
        );
        canvas.drawRRect(body, fill);
        // Upper deck windows (3 panes).
        for (var i = 0; i < 3; i++) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(
                w * (0.13 + i * 0.255),
                h * 0.20,
                w * 0.21,
                h * 0.18,
              ),
              Radius.circular(w * 0.03),
            ),
            cutout,
          );
        }
        // Lower deck windows (2 panes + door).
        for (var i = 0; i < 2; i++) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(
                w * (0.13 + i * 0.28),
                h * 0.46,
                w * 0.23,
                h * 0.18,
              ),
              Radius.circular(w * 0.03),
            ),
            cutout,
          );
        }
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.72, h * 0.46, w * 0.14, h * 0.24),
            Radius.circular(w * 0.02),
          ),
          cutout,
        );
        // Wheels.
        canvas.drawCircle(Offset(w * 0.27, h * 0.80), w * 0.095, fill);
        canvas.drawCircle(Offset(w * 0.72, h * 0.80), w * 0.095, fill);
        canvas.drawCircle(Offset(w * 0.27, h * 0.80), w * 0.035, cutout);
        canvas.drawCircle(Offset(w * 0.72, h * 0.80), w * 0.035, cutout);
        break;

      case TransitModePictogram.minibus:
        // Compact single-deck HK minibus van silhouette (sloped front nose).
        final path = Path()
          ..moveTo(w * 0.06, h * 0.72)
          ..lineTo(w * 0.06, h * 0.36)
          ..quadraticBezierTo(w * 0.06, h * 0.26, w * 0.16, h * 0.26)
          ..lineTo(w * 0.66, h * 0.26)
          ..quadraticBezierTo(w * 0.78, h * 0.26, w * 0.84, h * 0.40)
          ..lineTo(w * 0.93, h * 0.50)
          ..quadraticBezierTo(w * 0.96, h * 0.54, w * 0.95, h * 0.66)
          ..lineTo(w * 0.95, h * 0.72)
          ..close();
        canvas.drawPath(path, fill);
        // Side passenger window + front windshield.
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.14, h * 0.34, w * 0.42, h * 0.20),
            Radius.circular(w * 0.03),
          ),
          cutout,
        );
        final windshield = Path()
          ..moveTo(w * 0.62, h * 0.34)
          ..lineTo(w * 0.72, h * 0.34)
          ..lineTo(w * 0.84, h * 0.52)
          ..lineTo(w * 0.62, h * 0.52)
          ..close();
        canvas.drawPath(windshield, cutout);
        // Wheels.
        canvas.drawCircle(Offset(w * 0.27, h * 0.75), w * 0.10, fill);
        canvas.drawCircle(Offset(w * 0.73, h * 0.75), w * 0.10, fill);
        canvas.drawCircle(Offset(w * 0.27, h * 0.75), w * 0.038, cutout);
        canvas.drawCircle(Offset(w * 0.73, h * 0.75), w * 0.038, cutout);
        break;

      case TransitModePictogram.mtrTrain:
        // MTR train front with roof pantograph.
        canvas.drawLine(
          Offset(w * 0.34, h * 0.06),
          Offset(w * 0.66, h * 0.06),
          stroke,
        );
        canvas.drawLine(
          Offset(w * 0.50, h * 0.06),
          Offset(w * 0.36, h * 0.20),
          stroke,
        );
        canvas.drawLine(
          Offset(w * 0.50, h * 0.06),
          Offset(w * 0.64, h * 0.20),
          stroke,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.18, h * 0.20, w * 0.64, h * 0.58),
            Radius.circular(w * 0.14),
          ),
          fill,
        );
        // Front windshield.
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.26, h * 0.30, w * 0.48, h * 0.24),
            Radius.circular(w * 0.05),
          ),
          cutout,
        );
        // Headlights.
        canvas.drawCircle(Offset(w * 0.33, h * 0.66), w * 0.055, cutout);
        canvas.drawCircle(Offset(w * 0.67, h * 0.66), w * 0.055, cutout);
        // Rails.
        canvas.drawLine(
          Offset(w * 0.32, h * 0.79),
          Offset(w * 0.20, h * 0.94),
          stroke,
        );
        canvas.drawLine(
          Offset(w * 0.68, h * 0.79),
          Offset(w * 0.80, h * 0.94),
          stroke,
        );
        break;

      case TransitModePictogram.lrt:
        // Light Rail front silhouette (boxy wide cab + single-arm pantograph).
        canvas.drawLine(
          Offset(w * 0.30, h * 0.09),
          Offset(w * 0.70, h * 0.09),
          stroke,
        );
        canvas.drawLine(
          Offset(w * 0.50, h * 0.09),
          Offset(w * 0.50, h * 0.22),
          stroke,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.14, h * 0.22, w * 0.72, h * 0.56),
            Radius.circular(w * 0.08),
          ),
          fill,
        );
        // Twin split windshield.
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.22, h * 0.31, w * 0.25, h * 0.24),
            Radius.circular(w * 0.03),
          ),
          cutout,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.53, h * 0.31, w * 0.25, h * 0.24),
            Radius.circular(w * 0.03),
          ),
          cutout,
        );
        // Light bar.
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.30, h * 0.64, w * 0.40, h * 0.07),
            Radius.circular(w * 0.03),
          ),
          cutout,
        );
        // Rails.
        canvas.drawLine(
          Offset(w * 0.28, h * 0.80),
          Offset(w * 0.18, h * 0.94),
          stroke,
        );
        canvas.drawLine(
          Offset(w * 0.72, h * 0.80),
          Offset(w * 0.82, h * 0.94),
          stroke,
        );
        break;

      case TransitModePictogram.tram:
        // HK double-decker narrow tram with tall pantograph pole.
        canvas.drawLine(
          Offset(w * 0.28, h * 0.07),
          Offset(w * 0.72, h * 0.07),
          stroke,
        );
        canvas.drawLine(
          Offset(w * 0.50, h * 0.07),
          Offset(w * 0.50, h * 0.19),
          stroke,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.25, h * 0.19, w * 0.50, h * 0.64),
            Radius.circular(w * 0.07),
          ),
          fill,
        );
        // Upper deck window.
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.33, h * 0.27, w * 0.34, h * 0.16),
            Radius.circular(w * 0.03),
          ),
          cutout,
        );
        // Lower deck window.
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.33, h * 0.50, w * 0.34, h * 0.16),
            Radius.circular(w * 0.03),
          ),
          cutout,
        );
        // Center headlight.
        canvas.drawCircle(Offset(w * 0.50, h * 0.75), w * 0.045, cutout);
        // Bottom track line.
        canvas.drawLine(
          Offset(w * 0.20, h * 0.92),
          Offset(w * 0.80, h * 0.92),
          stroke,
        );
        break;

      case TransitModePictogram.ferry:
        // Ferry hull + double cabin + wave line.
        final cabin = RRect.fromRectAndRadius(
          Rect.fromLTWH(w * 0.22, h * 0.24, w * 0.56, h * 0.28),
          Radius.circular(w * 0.06),
        );
        canvas.drawRRect(cabin, fill);
        canvas.drawRect(Rect.fromLTWH(w * 0.42, h * 0.12, w * 0.16, h * 0.14), fill);
        // Cabin windows.
        for (var i = 0; i < 3; i++) {
          canvas.drawRect(
            Rect.fromLTWH(
              w * (0.28 + i * 0.16),
              h * 0.32,
              w * 0.11,
              h * 0.10,
            ),
            cutout,
          );
        }
        // Hull.
        final hull = Path()
          ..moveTo(w * 0.08, h * 0.54)
          ..lineTo(w * 0.92, h * 0.54)
          ..lineTo(w * 0.80, h * 0.76)
          ..lineTo(w * 0.20, h * 0.76)
          ..close();
        canvas.drawPath(hull, fill);
        // Wave underneath.
        final wave = Path()
          ..moveTo(w * 0.08, h * 0.88)
          ..quadraticBezierTo(w * 0.25, h * 0.80, w * 0.40, h * 0.88)
          ..quadraticBezierTo(w * 0.55, h * 0.96, w * 0.70, h * 0.88)
          ..quadraticBezierTo(w * 0.84, h * 0.80, w * 0.94, h * 0.88);
        canvas.drawPath(wave, stroke);
        break;
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _TransitModePainter oldDelegate) =>
      oldDelegate.mode != mode || oldDelegate.color != color;
}

/// Locked route badge rule (A9 + UI-ALL-8-fix3):
/// - Official operator color + distinct CustomPainter mode pictogram + route code ONLY
///   (NO operator abbreviations like `KMB`, `CTB`, `GMB`, `TRAM`).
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
    final isMtr = op == 'MTR' || op == 'AEL';
    final bg = isMtr
        ? HopHkTheme.mtrLineColor(op == 'AEL' ? 'AEL' : routeCode)
        : HopHkTheme.operatorColor(operatorCode);
    final fg = bg.computeLuminance() > 0.5
        ? const Color(0xFF0F172A)
        : Colors.white;
    final large = HopHkTheme.isLargeText(context);
    final label = isMtr
        ? _mtrLineNameZh(op == 'AEL' ? 'AEL' : routeCode)
        : stripGmbRegionPrefix(op, routeCode);
    final mode = modePictogramForOperator(operatorCode);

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
          TransitModeIcon(
            mode: mode,
            color: fg,
            size: compact ? 15 : 17,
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
