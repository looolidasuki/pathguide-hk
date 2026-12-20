import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'navigation_models.dart';

/// Pure-Flutter offline route preview canvas for OpenStreetMap walking routes.
/// Avoids any Google Maps SDK or API key requirement while providing clear
/// high-contrast visual feedback for sighted companions.
class OsmRouteMap extends StatelessWidget {
  const OsmRouteMap({super.key, this.route, this.destination});

  final WalkingRoute? route;
  final Place? destination;

  @override
  Widget build(BuildContext context) {
    final points = route?.polyline ?? const <Coordinate>[];
    return SizedBox(
      height: 220,
      width: double.infinity,
      child: Semantics(
        label: 'OpenStreetMap 步行路線預覽；文字指示及操作在地圖下方。',
        child: ExcludeSemantics(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: const Color(0xFFF3F6FA),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFF90A4AE)),
            ),
            child: Stack(
              children: [
                Positioned.fill(
                  child: CustomPaint(
                    painter: _OsmRoutePainter(
                      points: points,
                      destination: destination?.coordinate,
                    ),
                  ),
                ),
                const Positioned(
                  right: 10,
                  bottom: 8,
                  child: Text(
                    '© OpenStreetMap',
                    style: TextStyle(fontSize: 11, color: Color(0xFF455A64)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _OsmRoutePainter extends CustomPainter {
  _OsmRoutePainter({required this.points, required this.destination});

  final List<Coordinate> points;
  final Coordinate? destination;

  @override
  void paint(Canvas canvas, Size size) {
    final all = <Coordinate>[...points, ?destination];
    if (all.isEmpty) return;

    var minLat = all.first.latitude;
    var maxLat = all.first.latitude;
    var minLon = all.first.longitude;
    var maxLon = all.first.longitude;
    for (final c in all) {
      if (c.latitude < minLat) minLat = c.latitude;
      if (c.latitude > maxLat) maxLat = c.latitude;
      if (c.longitude < minLon) minLon = c.longitude;
      if (c.longitude > maxLon) maxLon = c.longitude;
    }

    final meanLatRad = ((minLat + maxLat) * 0.5) * math.pi / 180.0;
    final cosLat = math.cos(meanLatRad).clamp(0.1, 1.0);
    final rawW = math.max((maxLon - minLon) * cosLat, 1e-5);
    final rawH = math.max(maxLat - minLat, 1e-5);
    const pad = 24.0;
    final drawW = math.max(1.0, size.width - pad * 2);
    final drawH = math.max(1.0, size.height - pad * 2);
    final scale = math.min(drawW / rawW, drawH / rawH);
    final offsetX = (size.width - rawW * scale) * 0.5;
    final offsetY = (size.height - rawH * scale) * 0.5;

    Offset project(Coordinate c) {
      final x = offsetX + (c.longitude - minLon) * cosLat * scale;
      final y = offsetY + (maxLat - c.latitude) * scale;
      return Offset(x, y);
    }

    if (points.length >= 2) {
      final path = Path();
      final first = project(points.first);
      path.moveTo(first.dx, first.dy);
      for (var i = 1; i < points.length; i++) {
        final p = project(points[i]);
        path.lineTo(p.dx, p.dy);
      }
      final linePaint = Paint()
        ..color = const Color(0xFF1565C0)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 5
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;
      canvas.drawPath(path, linePaint);

      final startCenter = project(points.first);
      canvas.drawCircle(
        startCenter,
        7,
        Paint()..color = const Color(0xFF2E7D32),
      );
      canvas.drawCircle(
        startCenter,
        7,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }

    final destCoord = destination ?? (points.isNotEmpty ? points.last : null);
    if (destCoord != null) {
      final d = project(destCoord);
      canvas.drawCircle(d, 8, Paint()..color = const Color(0xFFD32F2F));
      canvas.drawCircle(
        d,
        8,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _OsmRoutePainter oldDelegate) =>
      oldDelegate.points != points || oldDelegate.destination != destination;
}
