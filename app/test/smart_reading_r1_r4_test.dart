import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/menu/menu_document.dart';
import 'package:pathguide/menu/menu_page.dart';
import 'package:pathguide/menu/menu_reader.dart';
import 'package:pathguide/menu/smart_reading_service.dart';
import 'package:pathguide/settings/app_settings.dart';
import 'package:pathguide/tts/announcer.dart' show Speaker;
import 'package:shared_preferences/shared_preferences.dart';

class _FakeMenuReader implements MenuReader {
  _FakeMenuReader(this.doc);
  final MenuDocument doc;

  @override
  bool get supported => true;

  @override
  Future<MenuDocument?> read(
    MenuImageSource source, {
    required VoidCallback onRecognizing,
  }) async {
    onRecognizing();
    return doc;
  }

  @override
  Future<MenuSpeechResult> listen({
    bool allowNetwork = false,
    required void Function(String) onPartial,
    required void Function(MenuSpeechPhase) onPhase,
  }) async =>
      const MenuSpeechResult(MenuSpeechOutcome.finalText, text: '牛腩飯');

  @override
  Future<void> finishListening() async {}

  @override
  Future<void> cancel() async {}

  @override
  void dispose() {}
}

class _FakeSpeaker implements Speaker {
  final spoken = <String>[];
  var stops = 0;

  @override
  Future<void> speak(String text) async => spoken.add(text);

  @override
  Future<void> stop() async => stops++;

  @override
  Future<List<String>> languages() async => const ['zh-HK', 'en-US'];
}

class _FakeSmartService implements SmartReadingService {
  _FakeSmartService({
    this.enabled = true,
    this.handler,
  });

  @override
  bool enabled;
  Future<SmartReadingResult> Function(Uint8List image, String question)? handler;
  var cancelCount = 0;
  var calls = 0;

  @override
  Future<SmartReadingResult> submit({
    required Uint8List imageBytes,
    String question = '',
  }) async {
    calls++;
    final h = handler;
    if (h != null) return h(imageBytes, question);
    return SmartReadingResult(
      mode: question.trim().isEmpty
          ? SmartReadingMode.fullRead
          : SmartReadingMode.qa,
      answer: '測試回覆：$question',
      citations: const ['牛腩飯 \$58'],
    );
  }

  @override
  Future<void> cancel() async => cancelCount++;
}

MenuDocument _sampleDoc({bool truncated = false}) => MenuDocument(
  entries: const [
    MenuEntry(text: '招牌牛腩飯 \$58', section: '主食', page: 1, uncertain: false),
    MenuEntry(text: '凍檸茶 \$22', section: '飲品', page: 1, uncertain: false),
  ],
  original: '招牌牛腩飯 \$58\n凍檸茶 \$22',
  pages: 1,
  readingLines: const [
    MenuLine(
      text: '招牌牛腩飯 \$58',
      page: 1,
      left: 0.1,
      top: 0.1,
      width: 0.8,
      height: 0.08,
      confidence: 0.95,
    ),
    MenuLine(
      text: '凍檸茶 \$22',
      page: 1,
      left: 0.1,
      top: 0.25,
      width: 0.6,
      height: 0.08,
      confidence: 0.92,
    ),
  ],
  truncated: truncated,
);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('R1 payload sends only single imageBase64, purpose, and question (no OCR/history)', () async {
    Map<String, Object?>? sent;
    final svc = FirebaseSmartReadingService(
      enabledOverride: true,
      invoker: (payload) async {
        sent = payload;
        return {
          'answer': '牛腩飯係 58 蚊。',
          'citations': ['招牌牛腩飯 \$58'],
          'uncertain': false,
          'truncated': false,
        };
      },
    );
    final res = await svc.submit(
      imageBytes: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]),
      question: '牛腩飯幾錢？',
    );
    expect(sent?.keys.toSet(), {'imageBase64', 'purpose', 'question'});
    expect(sent?['purpose'], 'qa');
    expect(sent?['question'], '牛腩飯幾錢？');
    expect(res.mode, SmartReadingMode.qa);
    expect(res.citations, ['招牌牛腩飯 \$58']);
    expect(res.isOfflineFallback, isFalse);
  });

  test('R2 invalidate discards late AI reply and prevents stale speech', () async {
    final gate = Completer<SmartReadingResult>();
    final svc = _FakeSmartService(handler: (_, _) => gate.future);
    final ctrl = SmartReadingController(svc);
    final future = ctrl.submit(
      imageBytes: Uint8List.fromList([1, 2, 3]),
      question: '幾錢？',
      offlineDocument: _sampleDoc(),
    );
    expect(ctrl.busy, isTrue);
    await ctrl.invalidate();
    expect(svc.cancelCount, 1);
    expect(ctrl.busy, isFalse);

    gate.complete(
      const SmartReadingResult(
        mode: SmartReadingMode.qa,
        answer: '過期回覆',
      ),
    );
    final out = await future;
    expect(out, isNull);
    expect(ctrl.result, isNull);
    ctrl.dispose();
  });

  test('R3 empty question triggers full_read without question key and surfaces truncation', () async {
    Map<String, Object?>? sent;
    final svc = FirebaseSmartReadingService(
      enabledOverride: true,
      invoker: (payload) async {
        sent = payload;
        return {
          'answer': '第一欄：牛腩飯 58 蚊。',
          'truncated': true,
        };
      },
    );
    final res = await svc.submit(
      imageBytes: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]),
      question: '   ',
    );
    expect(sent?.containsKey('question'), isFalse);
    expect(sent?['purpose'], 'full_read');
    expect(res.mode, SmartReadingMode.fullRead);
    expect(res.truncated, isTrue);
  });

  test('R4 offline fallback reads local OCR for fullRead and refuses offline AI Q&A', () async {
    final svc = _FakeSmartService(enabled: false);
    final ctrl = SmartReadingController(svc);
    final doc = _sampleDoc(truncated: true);

    final fullRes = await ctrl.submit(
      imageBytes: Uint8List.fromList([1, 2]),
      question: '',
      offlineDocument: doc,
    );
    expect(fullRes?.isOfflineFallback, isTrue);
    expect(fullRes?.mode, SmartReadingMode.fullRead);
    expect(fullRes?.truncated, isTrue);
    expect(fullRes?.answer, contains('招牌牛腩飯 \$58'));
    expect(svc.calls, 0);

    final qaRes = await ctrl.submit(
      imageBytes: Uint8List.fromList([1, 2]),
      question: '邊樣最抵食？',
      offlineDocument: doc,
    );
    expect(qaRes?.isOfflineFallback, isTrue);
    expect(qaRes?.uncertain, isTrue);
    expect(qaRes?.answer, contains('未能提供離線 AI 問答'));
    expect(svc.calls, 0);
    ctrl.dispose();
  });

  testWidgets('MenuPage arrow button toggles label, submits directly with no extra dialog, and keeps legacy menu mode', (tester) async {
    final settings = await AppSettings.load();
    final speaker = _FakeSpeaker();
    final svc = _FakeSmartService();
    final doc = _sampleDoc();
    await tester.pumpWidget(
      MaterialApp(
        home: MenuPage(
          settings: settings,
          onBack: () {},
          generalReading: true,
          reader: _FakeMenuReader(doc),
          speaker: speaker,
          smartReading: svc,
          currentImageBytes: () => Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('capture-menu')));
    await tester.pumpAndSettle();

    final handle = tester.ensureSemantics();
    try {
      final submitBtn = find.byKey(const ValueKey('smart-reading-submit'));
      await tester.ensureVisible(submitBtn);
      await tester.pumpAndSettle();

      // Empty input => arrow label is '完整朗讀'
      expect(find.byTooltip('完整朗讀'), findsOneWidget);
      // Tap arrow directly -> no confirmation dialog
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(svc.calls, 1);
      expect(find.byType(AlertDialog), findsNothing);

      // Enter question => arrow label switches to '送出問題'
      await tester.enterText(
        find.byKey(const ValueKey('smart-reading-input')),
        '牛腩飯幾錢？',
      );
      await tester.pump();
      expect(find.byTooltip('送出問題'), findsOneWidget);
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();
      expect(svc.calls, 2);
      expect(find.textContaining('測試回覆：牛腩飯幾錢？'), findsOneWidget);

      // Legacy menu mode toggle button remains preserved
      expect(find.text('菜單查價'), findsOneWidget);
    } finally {
      handle.dispose();
    }
  });
}
