import 'dart:async';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/tts/announcer.dart';
import 'package:pathguide/vision/recognition_session.dart';
import 'package:pathguide/vision/vision_source.dart';
import 'package:pathguide/vision/detection.dart';

class Camera implements VisionSource {
  final ready = Completer<VisionSourceStatus>();
  final events = StreamController<VisionFrame>.broadcast();
  int disposed = 0;
  @override
  String get displayName => 'test camera';
  @override
  Size get frameSize => const Size(100, 100);
  @override
  int get rotationDegrees => 0;
  @override
  double threshold = .3;
  @override
  Stream<VisionFrame> get frames => events.stream;
  @override
  Future<VisionSourceStatus> initialize() => ready.future;
  @override
  Future<VisionDiagnostics?> diagnostics() async => null;
  @override
  Future<void> dispose() async {
    disposed++;
  }
}

void main() {
  test('restart ignores late permission from the released camera', () async {
    final first = Camera(), second = Camera();
    final cameras = [first, second];
    final session = RecognitionSession(
      createSource: () => cameras.removeAt(0),
      announcer: Announcer(speaker: NullSpeaker()),
    );
    final start = session.setRunning(true);
    await Future<void>.delayed(Duration.zero);
    final stop = session.setRunning(false);
    final restart = session.setRunning(true);
    expect(first.disposed, 1);
    expect(session.source, isNull);
    first.ready.complete(const VisionSourceStatus(ok: true, message: 'old'));
    await start;
    await stop;
    await Future<void>.delayed(Duration.zero);
    expect(session.source, same(second));
    expect(session.ready, isFalse);
    expect(first.events.hasListener, isFalse);
    second.ready.complete(const VisionSourceStatus(ok: true, message: 'new'));
    await restart;
    expect(session.ready, isTrue);
    expect(session.status, 'new');
    session.dispose();
    await Future<void>.delayed(Duration.zero);
    expect([first.disposed, second.disposed], [1, 1]);
    await first.events.close();
    await second.events.close();
  });

  testWidgets('delayed, duplicate and older frames cannot renew navigation', (
    tester,
  ) async {
    final camera = Camera()
      ..ready.complete(const VisionSourceStatus(ok: true, message: 'ready'));
    final session = RecognitionSession(
      createSource: () => camera,
      announcer: Announcer(speaker: NullSpeaker()),
    );
    await session.setRunning(true);
    final now = DateTime.now().millisecondsSinceEpoch;
    Future<void> send(int observed) async {
      camera.events.add(
        VisionFrame(
          observedAtMs: observed,
          detections: const [],
          inferenceMs: 2,
          frameWidth: 100,
          frameHeight: 100,
        ),
      );
      await tester.pump();
    }

    await send(now - 3100);
    await send(now + 5000);
    expect(session.frame, isNull);
    await send(now - 2000);
    final accepted = session.frame;
    expect(accepted, isNotNull);
    await tester.pump(const Duration(milliseconds: 400));
    await send(now - 2000);
    await send(now - 2200);
    expect(session.frame, same(accepted));
    await tester.pump(const Duration(milliseconds: 600));
    expect(session.frame, isNull);
    expect(session.ready, isFalse);
    await send(DateTime.now().millisecondsSinceEpoch);
    expect(session.ready, isTrue);
    session.dispose();
    await tester.pump();
    await camera.events.close();
  });

  for (final closeStream in [true, false]) {
    testWidgets(
      'startup stream ${closeStream ? "closure" : "error"} beats late success',
      (tester) async {
        final camera = Camera();
        final session = RecognitionSession(
          createSource: () => camera,
          announcer: Announcer(speaker: NullSpeaker()),
        );
        final start = session.setRunning(true);
        await tester.pump();
        if (closeStream) {
          await camera.events.close();
        } else {
          camera.events.addError(StateError('lost stream'));
        }
        await tester.pump();
        final failure = session.failureNotice;
        expect(failure, isNotNull);
        camera.ready.complete(
          const VisionSourceStatus(ok: true, message: 'late success'),
        );
        await start;
        expect(session.ready, isFalse);
        await tester.pump(const Duration(seconds: 4));
        expect(session.failureNotice, failure);
        session.dispose();
        await tester.pump();
        if (!closeStream) await camera.events.close();
      },
    );
  }

  testWidgets(
    'expired navigation recognition withdraws speech and recovers on a new frame',
    (tester) async {
      final camera = Camera()
        ..ready.complete(const VisionSourceStatus(ok: true, message: 'ready'));
      final speaker = _Speaker();
      final announcer = Announcer(speaker: speaker);
      final session = RecognitionSession(
        createSource: () => camera,
        announcer: announcer,
      );
      await session.setRunning(true);
      const frame = VisionFrame(
        detections: [
          Detection(id: 7, score: .95, cx: .5, cy: .5, w: .2, h: .2),
        ],
        inferenceMs: 2,
        frameWidth: 100,
        frameHeight: 100,
      );
      camera.events.add(frame);
      await tester.pump();
      expect(session.frame, isNotNull);
      final stops = speaker.stops;
      await tester.pump(const Duration(seconds: 3));
      expect(session.frame, isNull);
      expect(announcer.enabled, isFalse);
      expect(speaker.stops, greaterThan(stops));
      expect(session.status, contains('結果已過期'));
      expect(session.ready, isFalse);
      camera.events.add(frame);
      await tester.pump();
      expect(session.frame, isNotNull);
      expect(session.ready, isTrue);
      expect(announcer.enabled, isTrue);
      session.dispose();
      await tester.pump();
      await camera.events.close();
    },
  );
  test(
    'late camera permission after stop cannot restart or retain frames',
    () async {
      final camera = Camera();
      final session = RecognitionSession(
        createSource: () => camera,
        announcer: Announcer(speaker: NullSpeaker()),
      );
      final start = session.setRunning(true);
      await Future<void>.delayed(Duration.zero);
      final stop = session.setRunning(false);
      expect(
        camera.disposed,
        1,
        reason: 'Release must reach native before permission returns',
      );
      camera.ready.complete(
        const VisionSourceStatus(ok: true, message: 'ready'),
      );
      await start;
      await stop;
      camera.events.add(
        const VisionFrame(
          detections: [],
          inferenceMs: 2,
          frameWidth: 100,
          frameHeight: 100,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(session.ready, false);
      expect(session.frame, isNull);
      expect(camera.disposed, 1);
      session.dispose();
      await camera.events.close();
    },
  );
  test('disposal during initialization releases the source after permission returns', () async {
    final camera = Camera();
    final session = RecognitionSession(
      createSource: () => camera,
      announcer: Announcer(speaker: NullSpeaker()),
    );
    final start = session.setRunning(true);
    await Future<void>.delayed(Duration.zero);
    session.dispose();
    camera.ready.complete(const VisionSourceStatus(ok: true, message: 'late'));
    await start;
    await Future<void>.delayed(Duration.zero);
    expect(camera.disposed, 1);
    await camera.events.close();
  });
  test(
    'a closed camera stream clears the current result and speech eligibility',
    () async {
      final camera = Camera();
      camera.ready.complete(
        const VisionSourceStatus(ok: true, message: 'ready'),
      );
      final announcer = Announcer(speaker: NullSpeaker());
      final session = RecognitionSession(
        createSource: () => camera,
        announcer: announcer,
      );
      await session.setRunning(true);
      camera.events.add(
        const VisionFrame(
          detections: [],
          inferenceMs: 2,
          frameWidth: 100,
          frameHeight: 100,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(session.frame, isNotNull);
      await camera.events.close();
      expect(session.frame, isNull);
      expect(session.ready, isFalse);
      expect(announcer.enabled, isFalse);
      await session.setRunning(false);
      session.dispose();
    },
  );
}

class _Speaker extends NullSpeaker {
  int stops = 0;
  @override
  Future<void> stop() async {
    stops++;
  }
}
