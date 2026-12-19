import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/menu/menu_page.dart';
import 'package:pathguide/menu/menu_document.dart';
import 'package:pathguide/menu/menu_reader.dart';
import 'package:pathguide/settings/app_settings.dart';
import 'package:pathguide/ui/app_theme.dart';

import 'support/fake_menu.dart';

class _HeldMenuSpeaker extends MenuTestSpeaker {
  final finished = Completer<void>();

  @override
  Future<void> speak(String text) {
    utterances.add(text);
    return finished.future;
  }

  @override
  Future<void> stop() async {
    if (utterances.isNotEmpty && !finished.isCompleted) finished.complete();
  }
}

void main() {
  const preview = String.fromEnvironment('PATHGUIDE_MENU_PREVIEWS');
  Future<void> capture(WidgetTester tester, String name) async {
    if (preview.isEmpty) return;
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const ValueKey('menu-preview')),
    );
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 1);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(preview).create(recursive: true);
      await File('$preview/$name.png').writeAsBytes(data!.buffer.asUint8List());
      image.dispose();
    });
  }

  Future<void> open(
    WidgetTester tester,
    FakeMenuReader reader,
    MenuTestSpeaker speaker, {
    double scale = 1,
    bool generalReading = false,
  }) async {
    ThemeData theme = buildAppTheme();
    if (preview.isNotEmpty && Platform.isMacOS) {
      await tester.runAsync(() async {
        final loader = FontLoader('MenuPreview')
          ..addFont(
            File('/System/Library/Fonts/STHeiti Light.ttc')
                .readAsBytes()
                .then((b) => ByteData.sublistView(b)),
          );
        await loader.load();
        final icons = FontLoader('MaterialIcons')
          ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
        await icons.load();
      });
      theme = theme.copyWith(
        textTheme: theme.textTheme.apply(fontFamily: 'MenuPreview'),
        primaryTextTheme: theme.primaryTextTheme.apply(
          fontFamily: 'MenuPreview',
        ),
      );
    }
    if (preview.isNotEmpty && tester.view.physicalSize.width > 500) {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }
    await tester.pumpWidget(
      RepaintBoundary(
        key: const ValueKey('menu-preview'),
        child: MaterialApp(
          theme: theme,
          builder: (ctx, child) => MediaQuery(
            data: MediaQuery.of(ctx)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: MenuPage(
            generalReading: generalReading,
            settings: AppSettings.memory(),
            reader: reader,
            speaker: speaker,
            onBack: () {},
          ),
        ),
      ),
    );
  }

  Future<void> read(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('capture-menu')));
    await tester.pumpAndSettle();
  }

  testWidgets('all and named categories keep the right selection and results', (
    tester,
  ) async {
    const lunch = '牛腩飯';
    const drink = '絲襪奶茶';
    final reader = FakeMenuReader()
      ..document = const MenuDocument(
        entries: [
          MenuEntry(text: lunch, section: '午餐', page: 1, uncertain: false),
          MenuEntry(text: drink, section: '飲品', page: 1, uncertain: false),
        ],
        original: '',
        pages: 1,
        truncated: false,
      );
    await open(tester, reader, MenuTestSpeaker());
    await read(tester);
    Finder chip(String label) => find.widgetWithText(ChoiceChip, label);
    bool selected(String label) =>
        tester.widget<ChoiceChip>(chip(label)).selected;
    final results = find.textContaining('目前 2 項');
    await tester.scrollUntilVisible(
      chip('飲品'),
      150,
      scrollable: find.byType(Scrollable).first,
    );
    expect(selected('全部'), isTrue);
    expect(results, findsOneWidget);
    await tester.tap(chip('飲品'));
    await tester.pumpAndSettle();
    expect(selected('飲品'), isTrue);
    expect(selected('全部'), isFalse);
    expect(find.textContaining('目前 1 項'), findsOneWidget);
    await tester.tap(chip('全部'));
    await tester.pumpAndSettle();
    expect(selected('全部'), isTrue);
    expect(results, findsOneWidget);
  });

  testWidgets('stop reading stays enabled during App playback', (tester) async {
    final speaker = _HeldMenuSpeaker();
    await open(tester, FakeMenuReader()..document = sampleMenu(), speaker);
    await read(tester);
    final stop = find.widgetWithText(OutlinedButton, '停止 App 朗讀');
    expect(tester.widget<OutlinedButton>(stop).onPressed, isNull);
    final voice = find.byKey(const ValueKey('voice-menu-search'));
    await tester.scrollUntilVisible(
      voice,
      150,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(voice);
    await tester.pumpAndSettle();
    expect(speaker.utterances.single, contains('牛腩飯'));
    expect(tester.widget<OutlinedButton>(stop).onPressed, isNotNull);
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(speaker.finished.isCompleted, isTrue);
    expect(tester.widget<OutlinedButton>(stop).onPressed, isNull);
  });

  testWidgets('large text keeps guided capture reachable on a small phone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final reader = FakeMenuReader();
    await open(
      tester,
      reader,
      MenuTestSpeaker(),
      generalReading: true,
      scale: 2,
    );
    final guided = find.byKey(const ValueKey('guided-capture-menu'));
    await tester.ensureVisible(guided);
    await tester.pumpAndSettle();
    await tester.tap(guided);
    await tester.pumpAndSettle();
    expect(reader.lastSource, MenuImageSource.guided);
    expect(tester.takeException(), isNull);
  });

  testWidgets('guided capture can cancel, fail and fall back to the camera', (
    tester,
  ) async {
    final reader = FakeMenuReader();
    await open(tester, reader, MenuTestSpeaker(), generalReading: true);
    final guided = find.byKey(const ValueKey('guided-capture-menu'));
    expect(tester.getSemantics(guided).label, contains('語音取景拍攝'));
    await tester.tap(guided);
    await tester.pumpAndSettle();
    expect(reader.lastSource, MenuImageSource.guided);
    expect(find.text('選取照片'), findsOneWidget);
    reader.readError = const MenuFailure('語音取景暫時未能使用，請改用一般拍攝或選取照片。');
    await tester.tap(guided);
    await tester.pumpAndSettle();
    expect(
      tester.getSemantics(find.byKey(const ValueKey('menu-status'))).label,
      contains('改用一般拍攝'),
    );
    reader.readError = null;
    await read(tester);
    expect(reader.lastSource, MenuImageSource.camera);
  });

  testWidgets('guided capture keeps menu mode when retaking', (tester) async {
    final reader = FakeMenuReader()..document = sampleMenu();
    await open(tester, reader, MenuTestSpeaker(), generalReading: true);
    final guided = find.byKey(const ValueKey('guided-capture-menu'));
    await tester.tap(guided);
    await tester.pumpAndSettle();
    await tester.tap(find.text('菜單查價'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(guided);
    await tester.tap(guided);
    await tester.pumpAndSettle();
    expect(reader.reads, 2);
    expect(reader.lastSource, MenuImageSource.guided);
    expect(find.text('返回文字結果'), findsOneWidget);
    expect(find.byKey(const ValueKey('scan-menu')), findsOneWidget);
  });

  testWidgets('only guided capture sends voice settings to iOS', (
    tester,
  ) async {
    const channel = MethodChannel('pathguide.test.guided');
    final calls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final reader = NativeMenuReader(
      channel: channel,
      includeGeneral: true,
      settings: AppSettings.memory(
        language: AppLanguage.english,
        speed: SpeechSpeed.fast,
      ),
    );
    addTearDown(reader.dispose);
    for (final source in MenuImageSource.values) {
      await reader.read(source, onRecognizing: () {});
      expect(calls.last.method, 'readMenu');
      final args = calls.last.arguments as Map;
      expect(args['source'], source.name);
      expect(args['includeGeneral'], true);
      final guided = source == MenuImageSource.guided;
      expect(args['english'], guided ? true : null);
      expect(args['speechRate'], guided ? SpeechSpeed.fast.rate : null);
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS}));

  testWidgets(
    'general reading keeps partial regions and switches modes without retaking',
    (tester) async {
      final menu = sampleMenu();
      final reader = FakeMenuReader()
        ..document = MenuDocument(
          entries: menu.entries,
          original: menu.original,
          pages: 1,
          truncated: false,
          readingLimited: true,
          readingLines: const [
            MenuLine(
              text: 'Exit A',
              page: 1,
              left: .1,
              top: .2,
              width: .24,
              height: .03,
              confidence: .9,
            ),
            MenuLine(
              text: '告示',
              page: 1,
              left: .6,
              top: .2,
              width: .25,
              height: .03,
              confidence: .3,
            ),
          ],
        );
      final speaker = MenuTestSpeaker();
      await open(tester, reader, speaker, generalReading: true);
      Future<void> tap(String text) async {
        final target = find.text(text);
        await tester.scrollUntilVisible(
          target,
          100,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await read(tester);
      expect(speaker.utterances, isEmpty);
      final status = tester.getSemantics(
        find.byKey(const ValueKey('menu-status')),
      );
      expect(status.label, contains('辨識完成'));
      expect(status.label, contains('部分文字'));
      expect(status.label, contains('次序待核對'));
      expect(status.label, isNot(contains('Exit A')));
      expect(find.text('版面次序待核對，請逐區閱讀。'), findsOneWidget);
      expect(find.text('可能只讀到部分文字，可查看現有內容或重拍。'), findsOneWidget);
      await tap('Exit A');
      expect(speaker.utterances, ['Exit A']);
      await tap('重讀上一段');
      expect(speaker.utterances, ['Exit A', 'Exit A']);
      final findWords = find.widgetWithText(FilledButton, '找字詞');
      expect(tester.getSize(findWords).height, greaterThanOrEqualTo(60));
      await tester.tap(findWords);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '告示');
      await tester.tap(find.widgetWithText(FilledButton, '搜尋'));
      await tester.pumpAndSettle();
      expect(find.text('Exit A'), findsNothing);
      await tester.ensureVisible(find.text('菜單查價'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('菜單查價'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('voice-menu-search')), findsOneWidget);
      expect(reader.reads, 1);
      await tester.ensureVisible(find.text('返回文字結果'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('返回文字結果'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ListTile, '告示'), findsOneWidget);
      reader.document = null;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('capture-menu')),
        -150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await read(tester);
      expect(find.text('告示'), findsNothing);
      expect(find.text('重讀上一段'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'spoken dish automatically searches and reads price without another confirmation',
    (tester) async {
      final reader = FakeMenuReader()..document = sampleMenu();
      final speaker = MenuTestSpeaker();
      await open(tester, reader, speaker);
      await read(tester);
      await tester.ensureVisible(
        find.byKey(const ValueKey('voice-menu-search')),
      );
      await tester.tap(find.byKey(const ValueKey('voice-menu-search')));
      await tester.pumpAndSettle();
      await capture(tester, 'menu-search');
      expect(reader.listens, 1);
      expect(find.text('牛腩飯'), findsOneWidget);
      expect(speaker.utterances.single, contains('\$48'));
      expect(speaker.utterances.single, isNot(contains('\$45')));
      expect(find.text('牛腩飯 \$48'), findsOneWidget);
      expect(find.text('叉燒飯 \$45'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'VoiceOver reads unpaired amounts only on request, after a warning',
    (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(
            accessibleNavigation: true,
            supportsAnnounce: true,
          );
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      MenuLine row(String text, double x, {double y = .1}) => MenuLine(
        text: text,
        page: 1,
        left: x,
        top: y,
        width: .15,
        height: .03,
        confidence: .95,
      );
      final reader = FakeMenuReader()
        ..document = parseMenu([
          row('牛腩飯', .1),
          row(r'$48', .4),
          row(r'$62', .7),
          row(r'$99', .4, y: .2),
        ], pages: 1);
      final speaker = MenuTestSpeaker();
      await open(tester, reader, speaker);
      await read(tester);
      tester.takeAnnouncements();
      final voice = find.byKey(const ValueKey('voice-menu-search'));
      await tester.ensureVisible(voice);
      await tester.tap(voice);
      await tester.pumpAndSettle();
      final first = tester.takeAnnouncements().single.message;
      expect(first, contains('未能確認價錢'));
      expect(first, isNot(contains(r'$')));
      final review = find.text('讀出同一行嘅價錢標記');
      await tester.scrollUntilVisible(
        review.hitTestable(),
        100,
        scrollable: find.byType(Scrollable).first,
        maxScrolls: 10,
      );
      await tester.pumpAndSettle();
      expect(tester.getSemantics(review).label, contains('牛腩飯'));
      await tester.tap(review);
      await tester.pumpAndSettle();
      final context = tester.takeAnnouncements().single.message;
      expect(context, startsWith('未能確認價錢'));
      expect(context, contains(r'$48'));
      expect(context, contains(r'$62'));
      expect(context, isNot(contains(r'$99')));
      expect(speaker.utterances, isEmpty);
    },
  );
  testWidgets('online speech fallback asks first and can be refused', (
    tester,
  ) async {
    // 斷言用的是**當前平台**的廠商名：臨時改 debugDefaultTargetPlatformOverride
    // 必須在測試體內復位，漏了會被 flutter_test 的 invariant 檢查抓到。
    final vendor = onlineVoiceVendorFor(defaultTargetPlatform);
    final reader = FakeMenuReader()
      ..document = sampleMenu()
      ..speechError = const MenuFailure(
        '沒有離線語音',
        code: 'offline_speech_unavailable',
      );
    final speaker = MenuTestSpeaker();
    await open(tester, reader, speaker);
    await read(tester);
    await tester.ensureVisible(find.byKey(const ValueKey('voice-menu-search')));
    await tester.tap(find.byKey(const ValueKey('voice-menu-search')));
    await tester.pumpAndSettle();
    expect(find.text('使用 $vendor 線上語音搜尋？'), findsOneWidget);
    expect(reader.listens, 1);
    await tester.tap(find.text('取消，改用文字'));
    await tester.pumpAndSettle();
    expect(reader.listens, 1);
    expect(speaker.utterances, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });
  test('★ 線上語音的廠商名：iOS=Apple、Android=Google、其餘=系統', () {
    // 隱私說明必須點對第三方服務：寫錯等於在錄音用途上騙人。
    expect(onlineVoiceVendorFor(TargetPlatform.iOS), 'Apple');
    expect(onlineVoiceVendorFor(TargetPlatform.android), 'Google');
    expect(onlineVoiceVendorFor(TargetPlatform.linux), '系統');
  });
  testWidgets(
    'two-times text retains usable capture, search and fixed stop controls',
    (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final reader = FakeMenuReader()..document = sampleMenu();
      final speaker = MenuTestSpeaker();
      await open(tester, reader, speaker, scale: 2);
      await tester.ensureVisible(find.byKey(const ValueKey('capture-menu')));
      await read(tester);
      await tester.scrollUntilVisible(
        find.byType(TextField),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(find.byType(TextField), '牛腩飯');
      await tester.ensureVisible(find.text('文字搜尋'));
      await tester.tap(find.text('文字搜尋'));
      await tester.pumpAndSettle();
      expect(speaker.utterances.single, contains('\$48'));
      expect(find.text('停止 App 朗讀'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await capture(tester, 'menu-large');
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'five searches each automatically speak once; empty speech asks to retry',
    (tester) async {
      final reader = FakeMenuReader()..document = sampleMenu();
      final speaker = MenuTestSpeaker();
      await open(tester, reader, speaker);
      await read(tester);
      for (var i = 0; i < 5; i++) {
        reader.phrase = i.isEven ? '唔該，我想食 牛腩飯呀' : '牛腩飯';
        await tester.ensureVisible(
          find.byKey(const ValueKey('voice-menu-search')),
        );
        await tester.tap(find.byKey(const ValueKey('voice-menu-search')));
        await tester.pumpAndSettle();
        expect(speaker.utterances.length, i + 1);
        expect(speaker.utterances.last, contains('48'));
      }
      reader.phrase = '';
      await tester.tap(find.byKey(const ValueKey('voice-menu-search')));
      await tester.pumpAndSettle();
      expect(speaker.utterances.length, 6);
      expect(speaker.utterances.last, contains('未收到可用語音'));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'permission inactive holds output until resume, actual background discards it',
    (tester) async {
      final wait = Completer<String?>();
      final reader = FakeMenuReader()
        ..document = sampleMenu()
        ..speechFuture = wait.future;
      final speaker = MenuTestSpeaker();
      await open(tester, reader, speaker);
      await read(tester);
      await tester.ensureVisible(
        find.byKey(const ValueKey('voice-menu-search')),
      );
      await tester.tap(find.byKey(const ValueKey('voice-menu-search')));
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      wait.complete('我想食牛腩飯');
      await tester.pumpAndSettle();
      expect(speaker.utterances, isEmpty);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(speaker.utterances.length, 1);
      final late = Completer<String?>();
      reader.speechFuture = late.future;
      final voice = find.byKey(const ValueKey('voice-menu-search'));
      await Scrollable.ensureVisible(tester.element(voice), alignment: .5);
      await tester.pumpAndSettle();
      await tester.tap(voice);
      await tester.pump();
      expect(reader.listens, 2);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      late.complete('我想食叉燒飯');
      await tester.pumpAndSettle();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(speaker.utterances.length, 1);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'VoiceOver uses announcement only, without competing result live region',
    (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(
            accessibleNavigation: true,
            supportsAnnounce: true,
          );
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      final announcements = <Object?>[];
      tester.binding.defaultBinaryMessenger
          .setMockDecodedMessageHandler<Object?>(SystemChannels.accessibility, (
            message,
          ) async {
            announcements.add(message);
            return null;
          });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger
            .setMockDecodedMessageHandler<Object?>(
              SystemChannels.accessibility,
              null,
            ),
      );
      final speaker = MenuTestSpeaker();
      await open(tester, FakeMenuReader()..document = sampleMenu(), speaker);
      await read(tester);
      await tester.ensureVisible(
        find.byKey(const ValueKey('voice-menu-search')),
      );
      await tester.tap(find.byKey(const ValueKey('voice-menu-search')));
      await tester.pumpAndSettle();
      expect(speaker.utterances, isEmpty);
      expect(announcements.where((m) => m.toString().contains('48')).length, 1);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'camera presentation hides Flutter without cancelling acquisition',
    (tester) async {
      final wait = Completer<MenuDocument?>();
      final reader = FakeMenuReader()
        ..notifyRecognizing = false
        ..readFuture = wait.future;
      final speaker = MenuTestSpeaker();
      await open(tester, reader, speaker);
      await tester.tap(find.byKey(const ValueKey('capture-menu')));
      await tester.pump();
      final before = reader.cancels;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(reader.cancels, before);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      wait.complete(sampleMenu());
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('voice-menu-search')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'Android camera return: recognizing starts before resume and is not cancelled',
    (tester) async {
      // 2026-11-22 真機：Android 在 Flutter 回前景前就回調 onActivityResult 並開始辨識；
      // 回前景途中的 hidden 若被當成「離開」，會取消辨識並令原生端重複回覆而崩潰。
      final gate = Completer<void>();
      final wait = Completer<MenuDocument?>();
      final reader = FakeMenuReader()
        ..recognizingGate = gate.future
        ..readFuture = wait.future;
      final speaker = MenuTestSpeaker();
      await open(tester, reader, speaker);
      await tester.tap(find.byKey(const ValueKey('capture-menu')));
      await tester.pump();
      final before = reader.cancels;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      gate.complete();
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      wait.complete(sampleMenu());
      await tester.pumpAndSettle();
      expect(reader.cancels, before);
      expect(find.byKey(const ValueKey('voice-menu-search')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets('camera failure is audible and capture can be retried', (
    tester,
  ) async {
    final reader = FakeMenuReader()
      ..readError = const MenuFailure('未獲相機權限，請在設定開啟。', code: 'camera_denied');
    final speaker = MenuTestSpeaker();
    await open(tester, reader, speaker);
    await read(tester);
    expect(speaker.utterances.single, contains('相機權限'));
    reader.readError = null;
    reader.document = sampleMenu();
    await read(tester);
    expect(reader.reads, 2);
    expect(find.byKey(const ValueKey('voice-menu-search')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('user tea menu voice query automatically reads variant prices', (
    tester,
  ) async {
    final data = jsonDecode(
      File('test/fixtures/menu/tea-menu.macos-vision.json').readAsStringSync(),
    ) as Map;
    final document = parseMenu(
      (data['lines'] as List).map((l) => MenuLine.fromMap(l as Map)).toList(),
      pages: 1,
    );
    final reader = FakeMenuReader()
      ..document = document
      ..phrase = '我想食，三文治';
    final speaker = MenuTestSpeaker();
    await open(tester, reader, speaker);
    await read(tester);
    await tester.ensureVisible(find.byKey(const ValueKey('voice-menu-search')));
    await tester.tap(find.byKey(const ValueKey('voice-menu-search')));
    await tester.pumpAndSettle();
    expect(speaker.utterances.single, contains('單拼 \$31'));
    expect(speaker.utterances.single, contains('雙拼 \$33'));
    expect(speaker.utterances.single, contains('三拼 \$36'));
    expect(speaker.utterances.single, isNot(contains('\$26')));
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('raw OCR dialog copies local diagnostics including geometry', (
    tester,
  ) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final reader = FakeMenuReader()..document = sampleMenu();
    await open(tester, reader, MenuTestSpeaker());
    await read(tester);
    await tester.scrollUntilVisible(
      find.text('查看辨識原文'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('查看辨識原文'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('複製排查資料'));
    await tester.pumpAndSettle();
    expect(copied, contains('完整價錢標記：2'));
    expect(copied, contains('x=0.100'));
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('phone OCR geometry automatically reads the queried dish price', (
    tester,
  ) async {
    final data = jsonDecode(
      File('test/fixtures/menu/dense-menu.iphone-selected.json')
          .readAsStringSync(),
    ) as Map;
    final document = parseMenu(
      (data['lines'] as List).map((l) => MenuLine.fromMap(l as Map)).toList(),
      pages: 1,
    );
    final reader = FakeMenuReader()
      ..document = document
      ..phrase = '我想食星洲炒烏冬';
    final speaker = MenuTestSpeaker();
    await open(tester, reader, speaker);
    await read(tester);
    await tester.ensureVisible(find.byKey(const ValueKey('voice-menu-search')));
    await tester.tap(find.byKey(const ValueKey('voice-menu-search')));
    await tester.pumpAndSettle();
    expect(speaker.utterances.single, contains('星洲炒烏冬 \$58'));
    expect(speaker.utterances.single, isNot(contains('未能確認價錢')));
    await tester.pumpWidget(const SizedBox());
  });
}
