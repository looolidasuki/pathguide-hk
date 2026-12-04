import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../navigation/navigation_models.dart';
import '../route_memory/route_platform_profile.dart';
import '../ui/app_theme.dart';
import 'outdoor_recorder.dart';
import 'outdoor_track.dart';

/// A background map driven by the recorder's filtered observations.
class OutdoorRecordingMap extends StatefulWidget {
  const OutdoorRecordingMap({
    super.key,
    required this.recorder,
    required this.english,
  });

  final OutdoorRecorder recorder;
  final bool english;
  static const viewType = 'hk.pathguide/outdoor-recording/map';

  @override
  State<OutdoorRecordingMap> createState() => _OutdoorRecordingMapState();
}

class _OutdoorRecordingMapState extends State<OutdoorRecordingMap> {
  MethodChannel? _channel;
  OutdoorPoint? _position;
  int _pointCount = -1;
  OutdoorMark? _lastMark;
  bool? _english;

  @override
  void didUpdateWidget(OutdoorRecordingMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync({bool initial = false}) {
    final channel = _channel;
    if (channel == null) return;
    final recorder = widget.recorder;
    final position = recorder.currentPosition;
    final lastMark = recorder.marks.lastOrNull;
    final changes = <String, Object?>{
      if (initial || position != _position)
        'position': position == null
            ? null
            : {...position.coordinate.toMap(), 'accuracy': position.accuracy},
      if (initial || recorder.pointCount != _pointCount)
        'segments': [
          for (final segment in recorder.recordedSegments)
            [for (final coordinate in segment) coordinate.toMap()],
        ],
      if (initial || lastMark != _lastMark || widget.english != _english)
        'marks': [
          for (final mark in recorder.marks)
            {
              ...mark.point.coordinate.toMap(),
              'label': widget.english ? mark.kind.en : mark.kind.zh,
            },
        ],
    };
    if (changes.isEmpty) return;
    _pointCount = recorder.pointCount;
    _lastMark = lastMark;
    _position = position;
    _english = widget.english;
    channel.invokeMethod<void>('update', changes);
  }

  @override
  Widget build(BuildContext context) {
    final position = widget.recorder.currentPosition;
    final coordinate = position?.coordinate;
    final en = widget.english;
    final String label;
    if (coordinate == null) {
      label = en ? 'Map. Current location unavailable.' : '地圖，目前位置未能確認。';
    } else {
      final lat = coordinate.latitude.toStringAsFixed(5);
      final lon = coordinate.longitude.toStringAsFixed(5);
      final metres = position!.accuracy.round();
      label = en
          ? 'Current location. Latitude $lat, longitude $lon. GPS accuracy $metres metres.'
          : '目前位置，緯度 $lat，經度 $lon。GPS 定位精度 $metres 米。';
    }
    return Semantics(
      container: true,
      image: true,
      label: label,
      excludeSemantics: true,
      child: ColoredBox(
        color: AppColors.surfaceRaised,
        child:
            !kIsWeb &&
                defaultTargetPlatform == TargetPlatform.iOS &&
                widget.recorder.pointCount > 0
            ? UiKitView(
                viewType: OutdoorRecordingMap.viewType,
                onPlatformViewCreated: (id) {
                  if (!mounted) return;
                  _channel = MethodChannel(
                    '${OutdoorRecordingMap.viewType}/$id',
                  );
                  _sync(initial: true);
                },
              )
            : !kIsWeb &&
                  RoutePlatform.isAndroid &&
                  widget.recorder.pointCount > 0
            ? CustomPaint(
                key: const ValueKey('android-outdoor-recording-map'),
                painter: _AndroidTrackMapPainter(
                  segments: [
                    for (final s in widget.recorder.recordedSegments)
                      s.toList(growable: false),
                  ],
                  position: position,
                  marks: widget.recorder.marks.toList(growable: false),
                ),
                child: const SizedBox.expand(),
              )
            : const SizedBox.expand(),
      ),
    );
  }
}

/// 離線即時軌跡畫布（Android）：免 Google Maps API Key，在平面座標上
/// 按實錄分段、最新 GPS 精度圈及路標自動縮放呈現。
class _AndroidTrackMapPainter extends CustomPainter {
  const _AndroidTrackMapPainter({
    required this.segments,
    required this.position,
    required this.marks,
  });

  final List<List<Coordinate>> segments;
  final OutdoorPoint? position;
  final List<OutdoorMark> marks;

  @override
  void paint(Canvas canvas, Size size) {
    final all = <Coordinate>[
      for (final seg in segments) ...seg,
      if (position != null) position!.coordinate,
      for (final m in marks) m.point.coordinate,
    ];
    if (all.isEmpty || size.isEmpty) return;

    final ref = position?.coordinate ?? all.last;
    final cosLat = math.cos(ref.latitude * math.pi / 180).clamp(0.1, 1.0);
    const metresPerDegLat = 111320.0;
    Offset toMetres(Coordinate c) => Offset(
      (c.longitude - ref.longitude) * metresPerDegLat * cosLat,
      -(c.latitude - ref.latitude) * metresPerDegLat,
    );

    final pts = [for (final c in all) toMetres(c)];
    var minX = pts.first.dx, maxX = pts.first.dx;
    var minY = pts.first.dy, maxY = pts.first.dy;
    for (final p in pts) {
      if (p.dx < minX) minX = p.dx;
      if (p.dx > maxX) maxX = p.dx;
      if (p.dy < minY) minY = p.dy;
      if (p.dy > maxY) maxY = p.dy;
    }
    final padMetres = math.max(12.0, position?.accuracy ?? 12.0);
    minX -= padMetres;
    maxX += padMetres;
    minY -= padMetres;
    maxY += padMetres;

    const inset = 20.0;
    final drawW = math.max(1.0, size.width - inset * 2);
    final drawH = math.max(1.0, size.height - inset * 2);
    final spanX = math.max(1.0, maxX - minX);
    final spanY = math.max(1.0, maxY - minY);
    final scale = math.min(drawW / spanX, drawH / spanY);
    final cx = (minX + maxX) / 2;
    final cy = (minY + maxY) / 2;
    Offset project(Coordinate c) {
      final m = toMetres(c);
      return Offset(
        size.width / 2 + (m.dx - cx) * scale,
        size.height / 2 + (m.dy - cy) * scale,
      );
    }

    final gridPaint = Paint()
      ..color = const Color(0x18FFFFFF)
      ..strokeWidth = 1;
    const stepPx = 48.0;
    for (double x = stepPx; x < size.width; x += stepPx) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), gridPaint);
    }
    for (double y = stepPx; y < size.height; y += stepPx) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }

    final routePaint = Paint()
      ..color = const Color(0xFF38BDF8)
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;
    for (final seg in segments) {
      if (seg.length < 2) continue;
      final path = Path();
      final first = project(seg.first);
      path.moveTo(first.dx, first.dy);
      for (var i = 1; i < seg.length; i++) {
        final p = project(seg[i]);
        path.lineTo(p.dx, p.dy);
      }
      canvas.drawPath(path, routePaint);
    }

    final markFill = Paint()..color = const Color(0xFFF59E0B);
    final markBorder = Paint()
      ..color = const Color(0xFFFFFFFF)
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;
    for (final m in marks) {
      final p = project(m.point.coordinate);
      canvas.drawCircle(p, 5.5, markFill);
      canvas.drawCircle(p, 5.5, markBorder);
    }

    if (position case final pos?) {
      final p = project(pos.coordinate);
      final accRadius = (pos.accuracy * scale).clamp(8.0, size.shortestSide / 2);
      canvas.drawCircle(
        p,
        accRadius,
        Paint()..color = const Color(0x2E38BDF8),
      );
      canvas.drawCircle(
        p,
        accRadius,
        Paint()
          ..color = const Color(0x8838BDF8)
          ..strokeWidth = 1.5
          ..style = PaintingStyle.stroke,
      );
      canvas.drawCircle(p, 7, Paint()..color = const Color(0xFF0EA5E9));
      canvas.drawCircle(
        p,
        7,
        Paint()
          ..color = const Color(0xFFFFFFFF)
          ..strokeWidth = 2.5
          ..style = PaintingStyle.stroke,
      );
    }
  }

  @override
  bool shouldRepaint(_AndroidTrackMapPainter old) =>
      old.segments.length != segments.length ||
      old.position != position ||
      old.marks.length != marks.length;
}
