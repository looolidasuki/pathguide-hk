import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/mall/mall_guidance_page.dart';
import 'package:pathguide/mall/mall_map.dart';
import 'package:pathguide/mall/mall_page.dart';
import 'package:pathguide/mall/mall_record_page.dart';
import 'package:pathguide/mall/mall_recording.dart';
import 'package:pathguide/mall/mall_store.dart';
import 'package:pathguide/settings/app_settings.dart';

import 'captured_route_store_test.dart' show TestVault;
import 'route_camera_fixture.dart';
import 'support/mall_fixture.dart';

Future<void> waitFor(WidgetTester tester, Finder target) async {
  for (var attempt = 0; attempt < 1200; attempt++) {
    await tester.pump(const Duration(milliseconds: 16));
    if (target.evaluate().isNotEmpty &&
        find.byType(LinearProgressIndicator).evaluate().isEmpty) {
      await tester.pumpAndSettle();
      return;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
  }
  expect(
    target,
    findsOneWidget,
    reason: find
        .byType(Text)
        .evaluate()
        .map((element) => (element.widget as Text).data)
        .whereType<String>()
        .join(' | '),
  );
}

Future<void> tapLabel(WidgetTester tester, String label) async {
  await tester.pumpAndSettle();
  final target = find.text(label);
  if (target.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      target,
      130,
      scrollable: find.byType(Scrollable).first,
    );
  }
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pump(const Duration(milliseconds: 350));
}

Finder field(String label) => find.byWidgetPredicate(
  (widget) => widget is TextField && widget.decoration?.labelText == label,
);

Future<void> fill(WidgetTester tester, String label, String value) =>
    tester.enterText(field(label), value);

Future<void> openPositionMenu(WidgetTester tester) async {
  final menu = find.byType(DropdownButton<String>).last;
  await tester.ensureVisible(menu);
  await tester.pumpAndSettle();
  await tester.tap(menu);
  await tester.pumpAndSettle();
}

Map<String, Object?> photoReply(
  Map<String, Object?> result,
  Uint8List grid,
  int sequence, {
  int? steps,
}) {
  final image = Uint8List.fromList([
    ...grid.take(2),
    255,
    254,
    0,
    3,
    sequence,
    ...grid.skip(2),
  ]);
  return {
    ...result,
    'jpeg': image,
    'width': 64,
    'height': 64,
    'byteCount': image.length,
    'sha256': sha256.convert(image).toString(),
    'header': {
      ...result['header'] as Map,
      'sequence': sequence,
      'rawWidth': 64,
      'rawHeight': 64,
      'uprightWidth': 64,
      'uprightHeight': 64,
      'ageMs': 1.0,
      'capturedHostSeconds': 100.0 + sequence - 0.001,
      'nativeNowHostSeconds': 100.0 + sequence,
      if (steps != null) ...{
        if (steps == 12) 'stationaryHostSeconds': 100.0 + sequence - 0.05,
        'walkingStatus': 'available',
        'walkingSteps': steps,
      },
    },
  };
}

Map<String, Object?> analyzeReply(
  Map<String, Object?> args,
  Uint8List feature, {
  List<String> text = const ['書局 OCR'],
}) => {
  ...args,
  'status': 'ok',
  'feature': feature,
  'featureSha': sha256.convert(feature).toString(),
  'text': args['includeText'] == false ? <String>[] : text,
  'ocrRevision': 3,
  'manualFloorConfirmationRequired': true,
};

void main() {
  testWidgets(
    'photographed start suggests a name and keeps the chosen direction after a pause',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('mall-start-pause-'),
      ))!;
      addTearDown(() => root.delete(recursive: true));
      final store = (await tester.runAsync(
        () => MallStore.open(root: root, vault: TestVault()),
      ))!;
      final draft = MallRecording(
        id: 'mall',
        name: '測試商場',
        floor: MallFork.floor,
      );
      final grid = File('test/fixtures/route_camera/synthetic-detail-grid.jpg')
          .readAsBytesSync();
      final native = RouteNativeFixture()
        ..changeCapture = (result) => photoReply(result, grid, 1);
      native.attach();
      addTearDown(native.detach);
      const vision = MethodChannel('hk.pathguide/route_landmark');
      native.messenger.setMockMethodCallHandler(
        vision,
        (call) async => call.method == 'cancel'
            ? null
            : analyzeReply(
                Map<String, Object?>.from(call.arguments as Map),
                Uint8List.fromList([1, 2, 3]),
                text: [' 萬寧 ', '萬寧', 'MANNINGS'],
              ),
      );
      addTearDown(
        () => native.messenger.setMockMethodCallHandler(vision, null),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: MallRecordPage(
            settings: AppSettings.memory(),
            recording: draft,
            store: store,
            previewBuilder: (_) => const SizedBox(),
          ),
        ),
      );
      await tapLabel(tester, '開啟錄路相機');
      await tapLabel(tester, '拍起點');
      await waitFor(tester, find.text('起點名稱'));
      expect(tester.widget<TextField>(field('起點名稱')).controller!.text, '萬寧');
      final directions = find.byType(SegmentedButton<MallDirection>);
      expect(
        tester.widget<SegmentedButton<MallDirection>>(directions).selected,
        {MallDirection.straight},
      );
      expect(
        tester
            .widget<SegmentedButton<MallDirection>>(directions)
            .segments
            .map((segment) => segment.value),
        [MallDirection.left, MallDirection.straight, MallDirection.right],
      );
      await tapLabel(tester, '左');
      expect(native.capturedResponse, isNotNull);
      final captured = native.capturedResponse;
      native.sendEvent('paused');
      await waitFor(tester, find.text('相機已暫停。'));
      await fill(tester, '起點名稱', 'A 入口');
      await tapLabel(tester, '確認記低');
      expect(
        draft.hasStart,
        isTrue,
        reason: 'Reopening must show the saved start as a place to resume.',
      );
      expect(
        draft.incomingId,
        isNull,
        reason: 'An interrupted camera must not authorize a new segment.',
      );
      expect(native.capturedResponse, same(captured));
      await tapLabel(tester, '開啟錄路相機');
      await waitFor(tester, find.text('由已錄位置繼續'));
      expect(find.text('拍起點'), findsNothing);
      await tapLabel(tester, '由已錄位置繼續');
      await tapLabel(tester, 'A 入口，拍攝方向左邊');
      await waitFor(tester, find.text('已記低 A 入口'));
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'companion records a fork, then a reopened app plans two shared routes',
    (tester) async {
      tester.view.physicalSize = const Size(450, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('mall-ui-'),
      ))!;
      addTearDown(() => root.delete(recursive: true));
      final vault = TestVault();
      var cameraSequence = 0;
      var recognized = <String>['書局 OCR'];
      final grid = File('test/fixtures/route_camera/synthetic-detail-grid.jpg')
          .readAsBytesSync();
      final native = RouteNativeFixture()
        ..changeCapture = (result) =>
            photoReply(result, grid, ++cameraSequence);
      native.attach();
      addTearDown(native.detach);
      const vision = MethodChannel('hk.pathguide/route_landmark');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(vision, (call) async {
            if (call.method == 'cancel') return null;
            final args = Map<String, Object?>.from(call.arguments as Map);
            final feature = Uint8List.fromList([cameraSequence, 1, 2]);
            return analyzeReply(args, feature, text: recognized);
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(vision, null),
      );

      final settings = AppSettings.memory();
      Widget app() => MaterialApp(
        home: MallPage(
          settings: settings,
          openStore: () => MallStore.open(root: root, vault: vault),
          previewBuilder: (_) => const SizedBox(),
        ),
      );

      await tester.pumpWidget(app());
      await waitFor(tester, find.text('新增商場並錄路'));
      expect(native.current, isNull);
      await tapLabel(tester, '新增商場並錄路');
      await fill(tester, '商場名稱', '測試商場');
      await fill(tester, '樓層名稱', '地下');
      await tapLabel(tester, '繼續錄路');
      await tapLabel(tester, '開啟錄路相機');
      await tapLabel(tester, '拍起點');
      await waitFor(tester, find.text('起點名稱'));
      await fill(tester, '起點名稱', '萬寧');
      await tapLabel(tester, '右');
      await tapLabel(tester, '確認記低');
      await waitFor(tester, find.text('已記低 萬寧'));
      expect(find.text('拍起點'), findsNothing);
      expect(find.text('揀下一段要行嘅方向。'), findsOneWidget);
      expect(find.text('完成錄路'), findsOneWidget);

      Future<void> more(String action) async {
        await tapLabel(tester, '更多操作');
        await tapLabel(tester, action);
      }

      Future<void> approach(String direction) async {
        await tapLabel(tester, direction);
        expect(find.text('拍分叉'), findsNothing);
        expect(find.text('拍店門'), findsNothing);
        expect(find.text('完成錄路'), findsNothing);
        await tapLabel(tester, '拍沿路相');
        await waitFor(tester, find.text('拍分叉'));
        expect(find.text('拍店門'), findsOneWidget);
        expect(find.text('拍沿路相'), findsNothing);
        expect(find.text('重拍沿路相'), findsNothing);
        expect(find.text('拍沿路店招'), findsNothing);
      }

      Future<void> door(String name, String side, {String aliases = ''}) async {
        final capturesBefore = cameraSequence;
        await tapLabel(tester, '拍店門');
        await waitFor(tester, find.text('店名'));
        final input = tester.widget<TextField>(field('店名'));
        expect(input.controller!.text, recognized.firstOrNull ?? '');
        if (recognized.length > 1) {
          await tapLabel(tester, '用「$name」做店名');
          expect(input.controller!.text, name);
        } else {
          await fill(tester, '店名', name);
        }
        if (aliases.isNotEmpty) await fill(tester, '別名，用逗號分隔', aliases);
        await tapLabel(tester, '行近時入口喺你邊一側');
        await tapLabel(tester, side);
        await tapLabel(tester, '確認記低');
        await waitFor(tester, find.text('已記低 $name'));
        expect(cameraSequence, capturesBefore + 1);
      }

      await approach('直行');
      tester.view.physicalSize = const Size(320, 568);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('拍分叉'));
      await tester.pumpAndSettle();
      expect(find.text('拍分叉').hitTestable(), findsOneWidget);
      expect(find.text('拍店門').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      tester.view.physicalSize = const Size(450, 900);
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      await tester.pumpAndSettle();
      final capturesBeforeRetake = cameraSequence;
      await more('重拍沿路相');
      await waitFor(tester, find.text('拍分叉'));
      expect(cameraSequence, capturesBeforeRetake + 1);
      recognized = ['優惠', 'KFC 分叉'];
      await tapLabel(tester, '拍分叉');
      await waitFor(tester, find.text('確認分叉'));
      final positionName = tester.widget<TextField>(field('位置名稱')).controller!;
      expect(positionName.text, '優惠');
      await tapLabel(tester, '用「KFC 分叉」做位置名稱');
      expect(positionName.text, 'KFC 分叉');
      await tapLabel(tester, '確認記低');
      await waitFor(tester, find.text('已記低 KFC 分叉'));
      final left = tester.getCenter(find.text('左'));
      final straight = tester.getCenter(find.text('直行'));
      final right = tester.getCenter(find.text('右'));
      expect([left.dy, right.dy], [straight.dy, straight.dy]);
      expect(left.dx, lessThan(straight.dx));
      expect(straight.dx, lessThan(right.dx));
      await tapLabel(tester, '左');
      expect(find.text('錄製方向 左轉'), findsOneWidget);
      expect(find.text('取消呢段'), findsNothing);
      await more('取消呢段');
      expect(find.text('完成錄路'), findsOneWidget);
      recognized = ['書局 OCR'];
      await more('拍沿路店招');
      await waitFor(tester, field('店名'));
      expect(tester.widget<TextField>(field('店名')).controller!.text, '書局 OCR');
      await tapLabel(tester, '稍後覆核');

      await approach('右');
      await tester.tap(find.byTooltip('暫停相機'));
      await waitFor(tester, find.text('開啟錄路相機'));
      await tapLabel(tester, '開啟錄路相機');
      await waitFor(tester, find.text('由已錄位置繼續'));
      expect(find.text('拍店門'), findsNothing);
      await tapLabel(tester, '由已錄位置繼續');
      await tapLabel(tester, 'KFC 分叉，由萬寧行過嚟嘅方向');
      await approach('右');
      recognized = ['書店 OCR'];
      await more('拍沿路店招');
      await waitFor(tester, field('店名'));
      expect(tester.widget<TextField>(field('店名')).controller!.text, '書店 OCR');
      await fill(tester, '店名', '書局');
      await tapLabel(tester, '採用店名');
      await waitFor(tester, find.text('已記低店招「書局」。'));
      recognized = ['優惠', '書店'];
      await door('書店', '右邊', aliases: '書局');
      await more('由已錄位置繼續');
      await tapLabel(tester, 'KFC 分叉，由萬寧行過嚟嘅方向');
      await approach('直行');
      recognized = [];
      await door('眼鏡舖', '左邊');
      await more('加起點');
      await waitFor(tester, find.text('起點名稱'));
      expect(tester.widget<TextField>(field('起點名稱')).controller!.text, isEmpty);
      expect(find.text('相片未讀到文字，可以手動輸入。'), findsOneWidget);
      await fill(tester, '起點名稱', '第二入口');
      await tapLabel(tester, '確認記低');
      await waitFor(tester, find.text('已記低 第二入口'));
      await approach('直行');
      await tapLabel(tester, '拍分叉');
      await waitFor(tester, find.text('確認分叉'));
      await openPositionMenu(tester);
      await tapLabel(tester, 'KFC 分叉');
      await tapLabel(tester, '確認記低');
      await waitFor(tester, find.text('接駁已錄走廊'));
      await tapLabel(tester, '接駁已錄走廊');
      await tapLabel(tester, '左轉，接往 書店');
      await tapLabel(tester, '完成錄路');
      await waitFor(tester, find.text('相機讀到 書局 OCR'));
      await waitFor(tester, find.text('已核對店名 書局'));
      await tapLabel(tester, '覆核店名');
      await fill(tester, '店名', '書店');
      await tapLabel(tester, '採用店名');
      await tapLabel(tester, '儲存路網');
      await waitFor(tester, find.text('測試商場'));

      // Dispose the application and its store owner, then reopen from disk.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.pumpWidget(app());
      await waitFor(tester, find.text('測試商場'));
      await tapLabel(tester, '測試商場');
      await waitFor(tester, find.text('搜尋店名、別名或舖號'));
      expect(find.text('地下 · 萬寧 · 拍攝方向右邊'), findsOneWidget);
      await fill(tester, '搜尋店名、別名或舖號', '書局');
      await tester.pump();
      await tapLabel(tester, '書店 · 地下');
      expect(find.text('去書店嘅路線已計好。'), findsOneWidget);
      expect(find.text('經 KFC 分叉'), findsOneWidget);
      await fill(tester, '搜尋店名、別名或舖號', '');
      await tester.pump();
      await tapLabel(tester, '眼鏡舖 · 地下');
      expect(find.text('去眼鏡舖嘅路線已計好。'), findsOneWidget);
      expect(find.text('經 KFC 分叉'), findsOneWidget);
      expect(find.text('經 眼鏡舖'), findsOneWidget);
      await openPositionMenu(tester);
      await tapLabel(tester, '地下 · 第二入口 · 沿拍攝方向');
      await tapLabel(tester, '書店 · 地下');
      expect(find.text('去書店嘅路線已計好。'), findsOneWidget);
      expect(find.text('經 KFC 分叉'), findsOneWidget);
      await openPositionMenu(tester);
      await tapLabel(tester, '地下 · KFC 分叉 · 由 第二入口 行近嘅面向');
      await tapLabel(tester, '書店 · 地下');
      expect(find.text('去書店嘅路線已計好。'), findsOneWidget);
      expect(find.text('經 KFC 分叉'), findsNothing);
      await tapLabel(tester, '補錄本商場');
      await tapLabel(tester, '繼續錄路');
      await waitFor(tester, find.byType(MallRecordPage));
      final reopenedDraft = tester
          .widget<MallRecordPage>(find.byType(MallRecordPage))
          .recording;
      final recordedSign = reopenedDraft.build().signs.values.singleWhere(
        (sign) => sign.name == '書局',
      );
      expect(recordedSign.segmentId, isNotNull);
      expect(recordedSign.shopId, isNotNull);
      expect(recordedSign.order, 0);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets('a cross-floor result names the shop, floor and coverage', (
    tester,
  ) async {
    final fork = MallFork();
    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('mall-floors-ui-'),
    ))!;
    addTearDown(() => root.delete(recursive: true));
    final store = (await tester.runAsync(() async {
      final store = await MallStore.open(root: root, vault: TestVault());
      final ground = await store.saveRecording(fork.recording);
      final draft = MallRecording(
        id: ground.map.id,
        name: ground.map.name,
        floor: const MallFloor('one', '一樓'),
        existing: ground,
      );
      draft.recordStart(
        name: '電梯外',
        facing: '向走廊',
        capture: mallCapture(ground.map.id, 21),
      );
      draft.beginSegment(MallDirection.straight);
      draft.recordApproach(mallCapture(ground.map.id, 22));
      draft.finishSegment(
        name: '一樓書店門外',
        capture: mallCapture(ground.map.id, 23),
        door: const MallDoorDetails(
          name: '書店',
          detail: '舖 102',
          side: MallSide.right,
        ),
      );
      await store.saveRecording(draft);
      return store;
    }))!;

    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      MaterialApp(
        home: MallPage(
          settings: AppSettings.memory(),
          openStore: () async => store,
        ),
      ),
    );
    await waitFor(tester, find.text('測試商場'));
    await tapLabel(tester, '測試商場');
    await waitFor(tester, find.text('搜尋店名、別名或舖號'));
    final upstairs = find.widgetWithText(ListTile, '書店 · 一樓 · 舖 102');
    expect(upstairs, findsOneWidget);
    expect(
      find.descendant(of: upstairs, matching: find.text('只提供同層路線。')),
      findsOneWidget,
    );
    expect(tester.widget<ListTile>(upstairs).onTap, isNull);
    expect(find.text('開始導航'), findsNothing);
    final spoken = tester.getSemantics(upstairs).label;
    expect(spoken, contains('書店 · 一樓 · 舖 102'));
    expect(spoken, contains('只提供同層路線。'));
    semantics.dispose();
  });

  testWidgets(
    'camera replay reaches the guidance screen and announces only verified cues',
    (tester) async {
      // The app only speaks the post-help hint in the foreground.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final fork = MallFork();
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('mall-guidance-ui-'),
      ))!;
      addTearDown(() => root.delete(recursive: true));
      final (store, saved) = (await tester.runAsync(() async {
        final store = await MallStore.open(root: root, vault: TestVault());
        return (store, await store.saveRecording(fork.recording));
      }))!;
      final grid = File('test/fixtures/route_camera/synthetic-detail-grid.jpg')
          .readAsBytesSync();
      var sequence = 0, compared = 0, activeReference = 0, textRequests = 0;
      var walkingStatus = 'denied';
      (int, int)? next;
      final native = RouteNativeFixture()
        ..changeCapture = (result) {
          final sample = next;
          if (sample == null) return {'status': 'no_frame'};
          next = null;
          activeReference = sample.$1;
          final reply = photoReply(result, grid, ++sequence, steps: sample.$2);
          (reply['header'] as Map)['walkingStatus'] = walkingStatus;
          return reply;
        };
      native.attach();
      addTearDown(native.detach);
      const channel = MethodChannel('hk.pathguide/route_landmark');
      final messenger = native.messenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancel') return null;
        final args = Map<String, Object?>.from(call.arguments as Map);
        if (call.method == 'analyze') {
          if (args['includeText'] != false) textRequests++;
          return analyzeReply(
            args,
            Uint8List.fromList(utf8.encode('feature $activeReference')),
          );
        }
        compared++;
        return {
          ...args,
          'status': 'ok',
          'distances': [
            for (final reference in args['references'] as List)
              listEquals(reference as Uint8List, args['query'] as Uint8List)
                  ? 2.0
                  : 20.0,
          ],
        };
      });
      final announcements = <String>[];
      messenger.setMockDecodedMessageHandler<Object?>(
        SystemChannels.accessibility,
        (Object? value) async {
          if (value is Map && value['type'] == 'announce') {
            announcements.add((value['data'] as Map)['message'] as String);
          }
          return null;
        },
      );
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockDecodedMessageHandler(
          SystemChannels.accessibility,
          null,
        );
      });
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(
            accessibleNavigation: true,
            supportsAnnounce: true,
          );
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push<MallSavedMap>(
                  MaterialPageRoute(
                    builder: (_) => MallGuidancePage(
                      settings: AppSettings.memory(),
                      store: store,
                      saved: saved,
                      startId: fork.start.id,
                      shopId: fork.bookShop.id,
                      previewBuilder: (_) => const SizedBox(),
                    ),
                  ),
                ),
                child: const Text('Enter guidance'),
              ),
            ),
          ),
        ),
      );
      await tapLabel(tester, 'Enter guidance');
      await waitFor(tester, find.text('暫停導航相機'));
      expect(native.current?['trackWalking'], isTrue);
      expect(announcements.last, contains('地下 · 萬寧 · 向 KFC'));

      Future<void> frame(int reference, int steps) async {
        final expected = compared + 1;
        next = (reference, steps);
        await tester.pump(const Duration(milliseconds: 801));
        for (var attempt = 0; attempt < 160 && compared < expected; attempt++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 2)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(compared, expected);
        await tester.pumpAndSettle();
      }

      await frame(1, 0);
      await frame(1, 0);
      expect(announcements.where((s) => s.contains('步行訊號未能使用')), hasLength(1));
      expect(announcements.any((s) => s.contains('開始去')), isFalse);
      walkingStatus = 'available';
      await frame(1, 0);
      await frame(1, 0);
      expect(announcements.any((s) => s.contains('開始去')), isFalse);
      await frame(1, 0);
      expect(announcements.last, contains('開始去'));
      await frame(2, 3);
      expect(announcements, contains('就到 KFC 分叉，準備右轉。'));
      expect(announcements, isNot(contains('到 KFC 分叉，喺呢度右轉。')));
      await frame(3, 6);
      expect(announcements, contains('到 KFC 分叉，喺呢度右轉。'));
      final beforeRepeat = announcements.length;
      await tapLabel(tester, '重聽下一步');
      expect(announcements.length, beforeRepeat + 1);
      expect(announcements.last, '到 KFC 分叉，喺呢度右轉。');
      native.sendEvent('paused');
      await waitFor(tester, find.text('開相機辨認位置'));
      expect(announcements.last, contains('方向提示已暫停'));
      await tapLabel(tester, '重聽下一步');
      expect(announcements.last, contains('相機已暫停'));
      await tapLabel(tester, '開相機辨認位置');
      await waitFor(tester, find.text('暫停導航相機'));
      await frame(3, 6);
      await frame(3, 6);
      await frame(4, 6);
      expect(find.text('再確認入口'), findsNothing);
      await frame(5, 9);
      await frame(6, 12);
      expect(find.text('再確認入口'), findsNothing);
      await frame(6, 12);
      await waitFor(tester, find.text('再確認入口'));
      expect(textRequests, greaterThan(0));
      expect(announcements, contains('已到 書店 記錄嘅入口位置。入口喺右邊。'));
      await tester.tap(find.byKey(const ValueKey('navigation-help')));
      await tester.pumpAndSettle();
      expect(find.text('求助，導航已暫停'), findsOneWidget);
      final beforeClosingHelp = announcements.length;
      final lastCamera = native.current;
      await tapLabel(tester, '關閉求助');
      await waitFor(tester, find.text('開相機辨認位置'));
      expect(find.text('再確認入口'), findsNothing);
      expect(announcements.length, beforeClosingHelp + 1);
      final resume = announcements.last;
      expect(resume, contains('按「開相機辨認位置」'));
      expect(resume, isNot(contains('右轉')));
      await tapLabel(tester, '重聽下一步');
      await tester.pumpAndSettle();
      expect(announcements.length, beforeClosingHelp + 2);
      expect(announcements.last, resume);
      expect(native.current, same(lastCamera));
      await tapLabel(tester, '結束導航');
      await waitFor(tester, find.text('Enter guidance'));
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
