import 'dart:async';

import 'package:flutter/foundation.dart';

import '../tts/announcer.dart';
import 'vision_source.dart';

/// Camera ownership for navigation. No photo storage/upload is performed.
/// Stop invalidates callbacks immediately; native start/stop remain serialized.
class RecognitionSession extends ChangeNotifier {
  RecognitionSession({
    required this.createSource,
    required this.announcer,
    this.speakObjects,
  });
  static const _unavailable = '辨識暫時不可用，請停止後重試。';
  final bool Function()? speakObjects;
  final VisionSource Function() createSource;
  final Announcer announcer;
  VisionSource? source;
  VisionFrame? frame;
  String status = '辨識已停止';
  bool requested = false,
      _initialized = false,
      _expired = false,
      _disposed = false;
  bool get ready => _initialized && !_expired;
  String? get failureNotice =>
      requested && !ready && status != '正在準備辨識…' ? status : null;
  int _generation = 0;
  StreamSubscription<VisionFrame>? _subscription;
  Future<void> _transition = Future<void>.value();
  Timer? _freshness;

  bool _isCurrent(int generation) => !_disposed && generation == _generation;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _streamFailed(int generation) {
    if (!_isCurrent(generation)) return;
    // A terminal stream event invalidates pending initialization too.
    ++_generation;
    _freshness?.cancel();
    _initialized = false;
    _cancelSpeech();
    frame = null;
    status = _unavailable;
    _notify();
  }

  void _cancelSpeech() {
    unawaited(announcer.cancel().catchError((Object _) {}));
  }

  void _armFreshness(int generation, Duration remaining) {
    _freshness?.cancel();
    _freshness = Timer(remaining, () {
      if (!_isCurrent(generation)) return;
      _expired = true;
      frame = null;
      _cancelSpeech();
      status = '結果已過期，正在重新取得。可停止後重試或返回。';
      _notify();
    });
  }

  Future<void>? _releaseSource() {
    final old = source;
    source = null;
    return old?.dispose();
  }

  Future<void> setRunning(bool value) {
    if (_disposed || value == requested) return _transition;
    requested = value;
    final generation = ++_generation;
    _cancelSpeech();
    _freshness?.cancel();
    frame = null;
    _initialized = false;
    _expired = false;
    status = value ? '正在準備辨識…' : '辨識已停止';
    _notify();
    // Stop reaches native immediately even while camera permission is pending.
    final stopping = value ? null : _releaseSource();
    _transition = _transition
        .then((_) async {
          await stopping;
          await _subscription?.cancel();
          _subscription = null;
          await _releaseSource();
          if (!_isCurrent(generation) || !requested) return;
          final next = createSource();
          source = next;
          final freshness = FrameFreshness();
          _subscription = next.frames.listen(
            (value) {
              if (!_isCurrent(generation) || !_initialized) return;
              final remaining = freshness.accept(value, DateTime.now());
              if (remaining == null) return;
              _expired = false;
              frame = value;
              status = value.detections.isEmpty
                  ? '暫未辨識到支援的物件。可繼續觀察或停止；不代表前方暢通。'
                  : '辨識中';
              _armFreshness(generation, remaining);
              announcer.enabled = speakObjects?.call() ?? true;
              if (announcer.enabled) announcer.onFrame(value.detections);
              _notify();
            },
            onError: (Object error) => _streamFailed(generation),
            onDone: () => _streamFailed(generation),
          );
          try {
            final result = await next.initialize();
            if (!_isCurrent(generation)) return;
            _initialized = result.ok;
            status = result.message;
            announcer.reset();
            announcer.enabled = ready;
            if (ready) _armFreshness(generation, FrameFreshness.lifetime);
          } catch (_) {
            if (!_isCurrent(generation)) return;
            status = _unavailable;
          }
          _notify();
        })
        .catchError((Object _) {
          if (!_isCurrent(generation)) return;
          _initialized = false;
          status = _unavailable;
          _notify();
        });
    return _transition;
  }

  @override
  void dispose() {
    unawaited(setRunning(false));
    _disposed = true;
    ++_generation;
    announcer.enabled = false;
    super.dispose();
  }
}
