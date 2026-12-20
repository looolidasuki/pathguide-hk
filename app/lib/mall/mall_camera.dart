import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../route_memory/route_frame_quality.dart';
import '../route_memory/route_landmark_client.dart';
import '../route_memory/route_observation_source.dart';
import 'mall_navigation.dart';
import 'mall_entrance_alignment.dart';
import 'mall_recording.dart';

/// Uses the shared route-camera lease. Operations from a stopped session
/// cannot deliver a reference photograph or observation to the Flutter page.
class MallCamera extends ChangeNotifier with WidgetsBindingObserver {
  MallCamera() {
    WidgetsBinding.instance.addObserver(this);
    if (_source.supported) {
      _events = _source.events.listen(
        (status) {
          if (status == RouteCaptureStatus.paused ||
              status == RouteCaptureStatus.stopUnconfirmed) {
            unawaited(stop(reason: status));
          }
        },
        onError: (Object _) =>
            unawaited(stop(reason: RouteCaptureStatus.failed)),
      );
    }
  }

  final _source = RouteObservationSource();
  final _analyzer = RouteLandmarkClient();
  final _entranceLayouts = <String, MallEntranceAlignment>{};
  Duration? _lastTextAt;
  final _clock = Stopwatch()..start();
  StreamSubscription<RouteCaptureStatus>? _events;
  RouteCaptureStatus status = RouteCaptureStatus.idle;
  int _epoch = 0;
  bool _capturing = false, _disposed = false;
  Future<bool>? _stopping;

  bool get running => status == RouteCaptureStatus.running;
  bool get supported => _source.supported;
  Duration get now => _clock.elapsed;

  void _report(RouteCaptureStatus next) {
    if (_disposed || status == next) return;
    status = next;
    notifyListeners();
  }

  Future<void> start(String id, int version, {bool walking = false}) async {
    if (_disposed ||
        running ||
        _stopping != null ||
        status == RouteCaptureStatus.starting) {
      return;
    }
    final epoch = ++_epoch;
    _lastTextAt = null;
    _report(RouteCaptureStatus.starting);
    final next = await _source.start(
      routeId: id,
      routeVersion: version,
      trackWalking: walking,
    );
    if (_disposed || epoch != _epoch) return;
    if (next == RouteCaptureStatus.running) {
      _report(next);
    } else {
      await stop(reason: next);
    }
  }

  Future<bool> stop({RouteCaptureStatus reason = RouteCaptureStatus.stopped}) {
    final pending = _stopping;
    if (pending != null) return pending;
    _epoch++;
    _report(RouteCaptureStatus.stopping);
    final stopping = _stop(reason);
    _stopping = stopping;
    return stopping;
  }

  Future<bool> _stop(RouteCaptureStatus reason) async {
    final cancelled = _analyzer.cancel();
    final result = await _source.stop();
    await cancelled;
    _stopping = null;
    final stopped = result == RouteCaptureStatus.stopped;
    _report(stopped ? reason : RouteCaptureStatus.stopUnconfirmed);
    return stopped;
  }

  Future<MallCapture?> photograph({bool includeText = false}) =>
      _capture((capture, _) async => capture, includeText: includeText);

  /// Compares [query] against multi-view template lists while respecting the
  /// native 64-reference per-call limit, reducing each `viewId` to its minimum
  /// distance across all templates.
  @visibleForTesting
  static Future<Map<String, double>> compareMultiViewTemplates(
    Uint8List query,
    Map<String, List<Uint8List>> references,
    Future<List<double>> Function(Uint8List query, List<Uint8List> batch)
    compareBatch, {
    int maxBatchSize = 64,
  }) async {
    final flatKeys = <String>[];
    final flatFeatures = <Uint8List>[];
    for (final entry in references.entries) {
      for (final feature in entry.value) {
        flatKeys.add(entry.key);
        flatFeatures.add(feature);
      }
    }
    final byView = <String, double>{};
    for (var offset = 0; offset < flatFeatures.length; offset += maxBatchSize) {
      final end = math.min(offset + maxBatchSize, flatFeatures.length);
      final distances = await compareBatch(
        query,
        flatFeatures.sublist(offset, end),
      );
      for (var i = 0; i < distances.length; i++) {
        final key = flatKeys[offset + i];
        final d = distances[i];
        final existing = byView[key];
        if (existing == null || d < existing) {
          byView[key] = d;
        }
      }
    }
    return byView;
  }

  Future<
    ({MallObservation observation, String? walkingStatus, Uint8List feature})?
  >
  observe(
    Map<String, List<Uint8List>> references, {
    required Map<String, Uint8List> entranceImages,
    required bool hasSigns,
  }) {
    final readText =
        hasSigns &&
        (_lastTextAt == null ||
            now - _lastTextAt! >= const Duration(seconds: 2));
    if (readText) _lastTextAt = now;
    return _capture((capture, at) async {
      if (now - at > MallNavigation.maximumFrameAge) return null;
      final byView = await compareMultiViewTemplates(
        capture.analysis.feature,
        references,
        _analyzer.compare,
      );
      final fields = capture.frame.observation;
      final motion = fields['stationaryHostSeconds'],
          captured = fields['capturedHostSeconds'];
      final still =
          motion is num &&
              motion.isFinite &&
              captured is num &&
              motion >= 0 &&
              captured >= motion &&
              captured - motion <= 0.30
          ? motion.toDouble()
          : null;
      String? aligned;
      if (still != null) {
        final (id, _) = MallNavigation.matchViews(byView, entranceImages.keys);
        if (id != null) {
          final layout = _entranceLayouts[id] ??=
              await MallEntranceAlignment.decode(entranceImages[id]!);
          final live = await MallEntranceAlignment.decode(capture.frame.bytes);
          if (layout.matches(live)) aligned = id;
        }
      }
      return (
        observation: MallObservation(
          sequence: fields['sequence'] as int,
          capturedAt: at,
          distances: byView,
          stationarySample: still,
          alignedEntranceView: aligned,
          text: capture.analysis.text,
          walkingSteps: fields['walkingSteps'] is int
              ? fields['walkingSteps'] as int
              : null,
        ),
        walkingStatus: fields['walkingStatus'] as String?,
        feature: capture.analysis.feature,
      );
    }, includeText: readText);
  }

  Future<T?> _capture<T>(
    Future<T?> Function(MallCapture capture, Duration capturedAt) use, {
    bool includeText = false,
  }) async {
    if (_disposed || !running || _capturing) return null;
    final epoch = _epoch;
    _capturing = true;
    final requestedAt = now;
    try {
      final result = await _source.capture();
      final frame = result.keyframe;
      if (_epoch != epoch || frame == null) return null;
      final age = (frame.observation['ageMs'] as num).toDouble();
      // The request duration is a conservative upper bound on delivery time.
      final capturedAt =
          requestedAt - Duration(microseconds: (age * 1000).ceil());
      if (!await RouteFrameQuality.usable(frame) || _epoch != epoch) {
        return null;
      }
      final analysis = await _analyzer.analyze(frame, includeText: includeText);
      if (_epoch != epoch) return null;
      final value = await use(MallCapture(frame, analysis), capturedAt);
      return _epoch == epoch && !_disposed ? value : null;
    } catch (_) {
      return null;
    } finally {
      _capturing = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      if (running || status == RouteCaptureStatus.starting) {
        unawaited(stop(reason: RouteCaptureStatus.paused));
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    unawaited(stop());
    unawaited(_events?.cancel());
    _analyzer.dispose();
    super.dispose();
  }
}
