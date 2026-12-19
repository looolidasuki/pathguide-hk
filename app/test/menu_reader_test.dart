import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/menu/menu_reader.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('hk.pathguide/menu');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.iOS);
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });
  Future<void> event(String method, Map<String, Object> args) async {
    final done = Completer<void>();
    messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
      (_) => done.complete(),
    );
    await done.future;
  }

  test('bridge forwards ready/finishing, awaits delayed final and ignores stale request events', () async {
    final result = Completer<Map<String, Object>>();
    String id = '';
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'listenMenuQuery') {
        id = (call.arguments as Map)['requestId'] as String;
        return result.future;
      }
      return null;
    });
    final reader = NativeMenuReader();
    final phases = <MenuSpeechPhase>[];
    final partials = <String>[];
    var completed = false;
    final job = reader
        .listen(
          allowNetwork: false,
          onPartial: partials.add,
          onPhase: phases.add,
        )
        .then((value) {
          completed = true;
          return value;
        });
    await Future<void>.delayed(Duration.zero);
    await event('speechPhase', {'requestId': id, 'phase': 'listening'});
    await event('speechPartial', {'requestId': 'old', 'text': '錯誤'});
    await event('speechPartial', {'requestId': id, 'text': '我想食'});
    await event('speechPhase', {'requestId': id, 'phase': 'finishing'});
    expect(completed, false);
    result.complete({'outcome': 'finalText', 'text': '我想食三文治'});
    expect((await job).text, '我想食三文治');
    expect(partials, ['我想食']);
    expect(phases, MenuSpeechPhase.values);
    reader.dispose();
  });
  test('only the current operation receives native updates', () async {
    final photo = Completer<Map<String, Object>?>();
    final ids = <String, String>{};
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'listenMenuQuery':
        case 'readMenu':
          ids[call.method] = (call.arguments as Map)['requestId'] as String;
          return call.method == 'readMenu'
              ? await photo.future
              : {'outcome': 'finalText', 'text': '我想食三文治'};
        default:
          return null;
      }
    });
    final reader = NativeMenuReader();
    addTearDown(reader.dispose);
    final voicePartials = <String>[];
    await reader.listen(
      allowNetwork: false,
      onPartial: voicePartials.add,
      onPhase: (_) {},
    );
    var ocrUpdates = 0;
    final read = reader.read(
      MenuImageSource.camera,
      onRecognizing: () => ocrUpdates++,
    );
    await Future<void>.delayed(Duration.zero);
    final ocrId = ids['readMenu']!;
    final oldVoiceId = ids['listenMenuQuery']!;
    expect(ocrId, isNot(oldVoiceId));
    await event('speechPartial', {'requestId': oldVoiceId, 'text': '舊語音'});
    await event('speechPartial', {'requestId': ocrId, 'text': '錯誤類型'});
    await event('recognizing', {'requestId': ocrId});
    expect(voicePartials, isEmpty);
    expect(ocrUpdates, 1);
    await reader.cancel();
    await event('recognizing', {'requestId': ocrId});
    expect(ocrUpdates, 1);
    photo.complete(null);
    expect(await read, isNull);
  });

  test('speech outcomes distinguish cancellation, silence and timeout', () {
    for (final outcome in MenuSpeechOutcome.values) {
      expect(
        MenuSpeechResult.fromMap({'outcome': outcome.name}).outcome,
        outcome,
      );
    }
    expect(MenuSpeechResult.fromMap(null).outcome, MenuSpeechOutcome.cancelled);
  });
}
