import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' hide Path;

import 'navigation_models.dart';
import 'osm_tile_cache.dart';

/// Real Hong Kong OpenStreetMap street-tile preview using pure-Dart
/// `flutter_map`, with live GPS blue dot, accuracy ring, and route polyline.
/// Retains a lightweight offline `CustomPaint` fallback canvas for offline
/// previews or deterministic testing.
class OsmRouteMap extends StatelessWidget {
  const OsmRouteMap({
    super.key,
    this.route,
    this.destination,
    this.currentPosition,
    this.currentAccuracyMeters,
    this.useFallbackCanvas = false,
    this.tileProvider,
  });

  final WalkingRoute? route;
  final Place? destination;
  final Coordinate? currentPosition;
  final double? currentAccuracyMeters;
  final bool useFallbackCanvas;
  final TileProvider? tileProvider;

  static const _defaultCenter = LatLng(22.3193, 114.1694);

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 220,
      width: double.infinity,
      child: Semantics(
        label: 'OpenStreetMap 步行路線預覽；文字指示及操作在地圖下方。',
        child: ExcludeSemantics(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: const Color(0xFFF3F6FA),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFF90A4AE)),
              ),
              child: Stack(
                children: [
                  Positioned.fill(
                    child: useFallbackCanvas
                        ? CustomPaint(
                            painter: _OsmRoutePainter(
                              points: route?.polyline ?? const <Coordinate>[],
                              destination: destination?.coordinate,
                              currentPosition: currentPosition,
                            ),
                          )
                        : _buildFlutterMap(),
                  ),
                  Positioned(
                    right: 8,
                    bottom: 6,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: const Color(0xCCFFFFFF),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 2,
                        ),
                        child: Text(
                          '© OpenStreetMap',
                          style: TextStyle(
                            fontSize: 11,
                            color: Color(0xFF263238),
                          ),
                        ),
                      ),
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

  Widget _buildFlutterMap() {
    final routePoints = <LatLng>[
      for (final c in route?.polyline ?? const <Coordinate>[])
        LatLng(c.latitude, c.longitude),
    ];
    final destPoint = destination == null
        ? null
        : LatLng(
            destination!.coordinate.latitude,
            destination!.coordinate.longitude,
          );
    final livePoint = currentPosition == null
        ? null
        : LatLng(currentPosition!.latitude, currentPosition!.longitude);

    final boundsPoints = <LatLng>[
      ...routePoints,
      ?destPoint,
      ?livePoint,
    ];

    final MapOptions options;
    if (boundsPoints.length >= 2 && _hasNonDegenerateSpan(boundsPoints)) {
      options = MapOptions(
        initialCameraFit: CameraFit.bounds(
          bounds: LatLngBounds.fromPoints(boundsPoints),
          padding: const EdgeInsets.all(28),
        ),
        interactionOptions: const InteractionOptions(
          flags:
              InteractiveFlag.pinchZoom |
              InteractiveFlag.drag |
              InteractiveFlag.doubleTapZoom,
        ),
      );
    } else {
      options = MapOptions(
        initialCenter: boundsPoints.isNotEmpty
            ? boundsPoints.first
            : _defaultCenter,
        initialZoom: 16,
        interactionOptions: const InteractionOptions(
          flags:
              InteractiveFlag.pinchZoom |
              InteractiveFlag.drag |
              InteractiveFlag.doubleTapZoom,
        ),
      );
    }

    final accuracy = currentAccuracyMeters;
    final showAccuracyRing =
        livePoint != null && accuracy != null && accuracy.isFinite && accuracy > 0;

    return FlutterMap(
      // Key strictly by route/destination ID so live GPS ticks never recreate
      // the tile map or reset pan/zoom state.
      key: ValueKey(route?.id ?? destination?.id),
      options: options,
      children: [
        TileLayer(
          urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
          userAgentPackageName: 'hk.pathguide.pathguide',
          tileProvider: tileProvider ?? DiskCachedOsmTileProvider(),
          errorTileCallback: (_, _, _) {},
        ),
        if (routePoints.length >= 2)
          PolylineLayer(
            polylines: [
              Polyline(
                points: routePoints,
                color: const Color(0xFF1565C0),
                strokeWidth: 5.5,
                borderStrokeWidth: 2.0,
                borderColor: Colors.white,
              ),
            ],
          ),
        if (showAccuracyRing)
          CircleLayer(
            circles: [
              CircleMarker(
                point: livePoint,
                radius: accuracy.clamp(3.0, 60.0),
                useRadiusInMeter: true,
                color: const Color(0x281976D2),
                borderColor: const Color(0x661976D2),
                borderStrokeWidth: 1.5,
              ),
            ],
          ),
        MarkerLayer(
          markers: [
            if (routePoints.length >= 2)
              Marker(
                point: routePoints.first,
                width: 18,
                height: 18,
                child: const DecoratedBox(
                  decoration: BoxDecoration(
                    color: Color(0xFF2E7D32),
                    shape: BoxShape.circle,
                    border: Border.fromBorderSide(
                      BorderSide(color: Colors.white, width: 2.5),
                    ),
                  ),
                ),
              ),
            if (destPoint != null || routePoints.isNotEmpty)
              Marker(
                point: destPoint ?? routePoints.last,
                width: 24,
                height: 24,
                child: const DecoratedBox(
                  decoration: BoxDecoration(
                    color: Color(0xFFD32F2F),
                    shape: BoxShape.circle,
                    border: Border.fromBorderSide(
                      BorderSide(color: Colors.white, width: 2.5),
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Color(0x40000000),
                        blurRadius: 4,
                        offset: Offset(0, 2),
                      ),
                    ],
                  ),
                ),
              ),
            if (livePoint != null)
              Marker(
                point: livePoint,
                width: 20,
                height: 20,
                child: const DecoratedBox(
                  decoration: BoxDecoration(
                    color: Color(0xFF1976D2),
                    shape: BoxShape.circle,
                    border: Border.fromBorderSide(
                      BorderSide(color: Colors.white, width: 3),
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Color(0x44000000),
                        blurRadius: 4,
                        offset: Offset(0, 1),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }

  static bool _hasNonDegenerateSpan(List<LatLng> points) {
    var minLat = points.first.latitude;
    var maxLat = points.first.latitude;
    var minLon = points.first.longitude;
    var maxLon = points.first.longitude;
    for (final p in points) {
      if (p.latitude < minLat) minLat = p.latitude;
      if (p.latitude > maxLat) maxLat = p.latitude;
      if (p.longitude < minLon) minLon = p.longitude;
      if (p.longitude > maxLon) maxLon = p.longitude;
    }
    return (maxLat - minLat) > 1e-5 || (maxLon - minLon) > 1e-5;
  }
}

class _OsmRoutePainter extends CustomPainter {
  _OsmRoutePainter({
    required this.points,
    required this.destination,
    required this.currentPosition,
  });

  final List<Coordinate> points;
  final Coordinate? destination;
  final Coordinate? currentPosition;

  @override
  void paint(Canvas canvas, Size size) {
    final all = <Coordinate>[...points, ?destination, ?currentPosition];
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

    if (currentPosition != null) {
      final cur = project(currentPosition!);
      canvas.drawCircle(cur, 7, Paint()..color = const Color(0xFF1976D2));
      canvas.drawCircle(
        cur,
        7,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _OsmRoutePainter oldDelegate) =>
      oldDelegate.points != points ||
      oldDelegate.destination != destination ||
      oldDelegate.currentPosition != currentPosition;
}
