import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/mall/mall_page.dart';
import 'package:pathguide/navigation/navigation_models.dart';
import 'package:pathguide/navigation/navigation_services.dart';
import 'package:pathguide/outdoor_routes/outdoor_recording_page.dart';
import 'package:pathguide/outdoor_routes/outdoor_recording_map.dart';
import 'package:pathguide/outdoor_routes/outdoor_replay_page.dart';
import 'package:pathguide/outdoor_routes/outdoor_route_list.dart';
import 'package:pathguide/outdoor_routes/outdoor_route_store.dart';
import 'package:pathguide/outdoor_routes/outdoor_track.dart';
import 'package:pathguide/route_memory/route_package.dart';
import 'package:pathguide/route_memory/route_audio_note_dialog.dart';
import 'package:pathguide/settings/app_settings.dart';
import 'package:pathguide/tts/announcer.dart';
import 'package:pathguide/ui/app_shell.dart';
import 'package:pathguide/vision/detection.dart';
import 'package:pathguide/vision/vision_source.dart';

import 'recognition_session_test.dart' as camera_fixture;

import 'outdoor_route_fixtures.dart';
import 'support/route_audio_fixture.dart';

class TestLocation implements LocationService {
  final events = StreamController<LocationFix>.broadcast(
    sync: true,
    onCancel: () {},
  );
  int starts = 0, stops = 0;
  final awake = <bool>[];

  @override
  Stream<LocationFix> get updates => events.stream;
  @override
  Future<LocationFix> current() async => throw UnimplementedError();
  @override
  Future<void> start() async => starts++;
  @override
  Future<void> stop() async => stops++;
  @override
  Future<void> keepAwake(bool enabled) async => awake.add(enabled);
  @override
  Future<String?> address(Coordinate coordinate) async =>
      throw UnimplementedError();
}

class RecordingSpeaker extends NullSpeaker {
  final spoken = <String>[];
  @override
  Future<void> speak(String text) async => spoken.add(text);
}

class DelayedStopSpeaker extends RecordingSpeaker {
  final release = Completer<void>();
  int stops = 0;

  @override
  Future<void> stop() {
    stops++;
    return release.future;
  }
}

class TestStore implements OutdoorRouteStore {
  int writes = 0;
  RouteSnapshot? snapshot;

  @override
  Future<RouteSnapshot> save(String id, String name, OutdoorTrack track) async {
    if (++writes == 1) throw const RouteStoreFailure(RouteProblem.io);
    return snapshot = RouteSnapshot(
      RouteDocument(
        id: id,
        name: name,
        buildingId: 'outdoor',
        nodes: const [],
        edges: const [],
        source: RouteContentSource.outdoor,
        outdoor: track,
      ),
      1,
      track.draftReason == null,
      'fixture',
    );
  }

  @override
  Future<RouteLibraryListing> list() async {
    final saved = snapshot!;
    return RouteLibraryListing([
      RouteLibraryEntry(
        id: saved.document.id,
        name: saved.document.name,
        revision: 1,
        versions: const [1],
        rollbackVersions: const [],
        draftVersion: saved.published ? null : 1,
        activeVersion: saved.published ? 1 : null,
      ),
    ], 0);
  }

  @override
  Future<RouteSnapshot> read(RouteLibraryEntry entry) async => snapshot!;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Replace the native view only at the binary messenger boundary.
List<Map> captureRecordingMap() {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final changes = <Map>[];
  messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
    call,
  ) async {
    if (call.method == 'create') {
      final args = call.arguments as Map;
      expect(args['viewType'], OutdoorRecordingMap.viewType);
      final channel = MethodChannel(
        '${OutdoorRecordingMap.viewType}/${args['id']}',
      );
      messenger.setMockMethodCallHandler(channel, (update) async {
        expect(update.method, 'update');
        changes.add(update.arguments as Map);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }
    return null;
  });
  addTearDown(
    () =>
        messenger.setMockMethodCallHandler(SystemChannels.platform_views, null),
  );
  return changes;
}

void main() {
  testWidgets('a new GPS fix supersedes waiting speech during a slow stop', (
    t,
  ) async {
    final location = TestLocation(), speech = DelayedStopSpeaker();
    addTearDown(location.events.close);
    await t.pumpWidget(
      MaterialApp(
        home: OutdoorRecordingPage(
          settings: AppSettings.memory(),
          location: location,
          speaker: speech,
          clock: () => elapsed(0),
          wallClock: () => at(0),
        ),
      ),
    );
    await t.pump();
    expect(speech.stops, 1);
    location.events.add(fix(0, 0, 0));
    await t.pump();
    expect(speech.stops, 2);
    expect(speech.spoken, isEmpty);
    speech.release.complete();
    await t.pump();
    expect(speech.spoken.single, startsWith('GPS 定位已確認，錄製中。'));
  });

  testWidgets(
    'iPhone navigation opens separate outdoor tools and the mall library',
    (t) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final methods = <String>[];
      const nav = MethodChannel('hk.pathguide/navigation');
      const events = MethodChannel('hk.pathguide/navigation/location');
      messenger.setMockMethodCallHandler(nav, (call) async {
        methods.add(call.method);
        if (call.method == 'startLocation') {
          expect((call.arguments as Map)['recordedTrack'], isTrue);
        }
        return null;
      });
      messenger.setMockMethodCallHandler(events, (_) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(nav, null);
        messenger.setMockMethodCallHandler(events, null);
      });
      await t.pumpWidget(
        MaterialApp(
          home: AppShell(
            settings: AppSettings.memory(),
            initialSection: AppSection.navigation,
          ),
        ),
      );
      expect(find.byType(FilledButton), findsNWidgets(2));
      expect(find.text('我的路線'), findsNothing);
      expect(find.text('錄製新路線'), findsNothing);
      await t.tap(find.widgetWithText(FilledButton, '戶外導航'));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(FilledButton, '搜尋目的地'));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('navigation-home')), findsOneWidget);
      await t.tap(find.text('返回戶外導航'));
      await t.pumpAndSettle();

      final outdoor = find.widgetWithText(FilledButton, '錄製戶外路線');
      await t.tap(outdoor);
      await t.pumpAndSettle();
      expect(find.byType(OutdoorRecordingPage), findsOneWidget);
      expect(find.byType(UiKitView), findsNothing);
      expect(methods, contains('startLocation'));
      await t.pageBack();
      await t.pumpAndSettle();
      expect(methods, contains('stopLocation'));

      await t.tap(find.widgetWithText(FilledButton, '已錄戶外路線'));
      await t.pumpAndSettle();
      expect(find.byType(OutdoorRouteList), findsOneWidget);
      expect(find.byType(MallPage), findsNothing);
      await t.pageBack();
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('返回路線導航'));
      await t.pumpAndSettle();

      await t.tap(find.widgetWithText(FilledButton, '室內導航'));
      // The mall library can still be loading during the page transition.
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.byType(MallPage), findsOneWidget);
      expect(find.text('商場搵舖'), findsOneWidget);
      expect(find.text('錄製新路線'), findsNothing);
      expect(find.byType(OutdoorRouteList), findsNothing);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('navigation-hub')), findsOneWidget);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets('Android navigation explains iPhone-only indoor access', (
    t,
  ) async {
    await t.pumpWidget(
      MaterialApp(
        home: AppShell(
          settings: AppSettings.memory(),
          initialSection: AppSection.navigation,
        ),
      ),
    );
    final indoor = find.widgetWithText(FilledButton, '室內導航');
    expect(t.widget<FilledButton>(indoor).onPressed, isNull);
    expect(find.text('室內導航目前先支援 iPhone。'), findsOneWidget);
    await t.tap(find.widgetWithText(FilledButton, '戶外導航'));
    await t.pumpAndSettle();
    expect(find.widgetWithText(FilledButton, '搜尋目的地'), findsOneWidget);
    expect(find.text('錄製戶外路線'), findsNothing);
    expect(find.text('已錄戶外路線'), findsNothing);
  }, variant: TargetPlatformVariant({TargetPlatform.android}));

  testWidgets(
    '15-second VoiceOver flow reports inline marks, undo and save retry',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(430, 932);
      addTearDown(t.view.reset);
      t.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(
            accessibleNavigation: true,
            supportsAnnounce: true,
          );
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final semantics = t.ensureSemantics();

      final announcements = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockDecodedMessageHandler(SystemChannels.accessibility, (
        message,
      ) async {
        if (message is Map) {
          if (message['type'] == 'announce') {
            announcements.add((message['data'] as Map)['message'] as String);
          }
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockDecodedMessageHandler(
          SystemChannels.accessibility,
          null,
        ),
      );
      final location = TestLocation(),
          store = TestStore(),
          settings = AppSettings.memory();
      addTearDown(location.events.close);
      var seconds = 0;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Column(
                children: [
                  FilledButton(
                    onPressed: () => Navigator.push<String>(
                      ctx,
                      MaterialPageRoute(
                        builder: (_) => OutdoorRecordingPage(
                          settings: settings,
                          location: location,
                          speaker: NullSpeaker(),
                          clock: () => elapsed(seconds),
                          wallClock: () => at(seconds),
                          openStore: () async => store,
                        ),
                      ),
                    ),
                    child: const Text('Open recorder'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.push<void>(
                      ctx,
                      MaterialPageRoute(
                        builder: (_) => Scaffold(
                          body: OutdoorRouteList(
                            settings: settings,
                            openStore: () async => store,
                          ),
                        ),
                      ),
                    ),
                    child: const Text('我的路線'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      Future<void> tap(String label) async {
        final target = find.text(label).last;
        await t.ensureVisible(target);
        await t.tap(target);
        await t.pumpAndSettle();
      }

      await tap('Open recorder');
      expect(announcements, contains(contains('等緊新鮮')));
      expect(find.byType(UiKitView), findsNothing);
      location.events.add(fix(0, 0, 0, speed: null));
      await t.pump();
      expect(announcements.last, startsWith('GPS 定位已確認，錄製中。'));
      expect(announcements.last, contains('記低起點地標同面向'));
      final afterOpen = announcements.length;
      seconds = 10;
      await t.pump(const Duration(seconds: 10));
      expect(announcements.length, afterOpen);
      await tap('左前方');
      seconds = 15;
      await t.pump(const Duration(seconds: 5));
      await tap('台階');
      expect(announcements, containsAllInOrder(['已加路標，左前方。', '已加路標，台階。']));
      expect(find.bySemanticsLabel(RegExp('累計距離 0 米')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('錄製時間 0 分 15 秒')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('軌跡點 1')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('路標 2')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('速度暫未能確定')), findsOneWidget);
      expect(find.text('加路標'), findsNothing);
      expect(find.text('左前方').hitTestable(), findsOneWidget);
      expect(find.bySemanticsLabel('撤銷上個路標'), findsOneWidget);
      await tap('撤銷');
      expect(announcements.last, '已撤銷上個路標，台階。');
      expect(find.bySemanticsLabel(RegExp('路標 1')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('累計距離 0 米')), findsOneWidget);
      await tap('結束並保存');
      expect(location.stops, 1);
      expect(find.textContaining('起點一個軌跡點'), findsOneWidget);
      await t.enterText(find.byType(TextField), '原地驗收');
      await tap('保存路線');
      expect(find.textContaining('錄製仍然保留'), findsOneWidget);
      expect(find.text('原地驗收'), findsOneWidget);
      await tap('再試保存');
      expect(store.writes, 2);
      expect(
        store.snapshot!.document.outdoor!.marks.single.kind,
        OutdoorMarkKind.aheadLeft,
      );
      await tap('我的路線');
      await tap('原地驗收');
      expect(find.byType(OutdoorReplayPage), findsOneWidget);
      expect(find.textContaining('起點一個軌跡點'), findsOneWidget);
      expect(find.text('開始重行'), findsNothing);
      expect(t.takeException(), isNull);
      semantics.dispose();
    },
  );

  testWidgets(
    'VoiceOver explains an unmatched pause, retry and ready to replay before saving',
    (t) async {
      t.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(
            accessibleNavigation: true,
            supportsAnnounce: true,
          );
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final location = TestLocation(), speech = RecordingSpeaker();
      addTearDown(location.events.close);
      var seconds = 0;
      await t.pumpWidget(
        MaterialApp(
          home: OutdoorRecordingPage(
            settings: AppSettings.memory(),
            location: location,
            speaker: speech,
            clock: () => elapsed(seconds),
            wallClock: () => at(seconds),
          ),
        ),
      );
      await t.pump();
      Future<void> tap(String label) async {
        await t.tap(find.text(label));
        await t.pumpAndSettle();
      }

      for (seconds = 0; seconds <= 15; seconds++) {
        location.events.add(fix(seconds, seconds * 2, 0));
      }
      await t.pump();
      t.takeAnnouncements();
      await tap('暫停');
      expect(t.takeAnnouncements().single.message, contains('原地繼續'));
      expect(find.text('台階'), findsNothing);
      seconds = 30;
      await tap('原地繼續');
      expect(t.takeAnnouncements().single.message, contains('未恢復錄製'));
      expect(find.text('取消核對'), findsOneWidget);
      seconds = 31;
      location.events.add(fix(31, 75, 0, speed: 0));
      await t.pumpAndSettle();
      expect(location.stops, 2);
      final mismatch = t.takeAnnouncements().single.message;
      expect(mismatch, contains('唔吻合'));
      expect(mismatch, contains('結束並保存之前路段'));
      await tap('重聽錄製狀態');
      expect(t.takeAnnouncements().single.message, mismatch);
      await tap('原地繼續');
      t.takeAnnouncements();
      seconds = 32;
      location.events.add(fix(32, 30, 0, speed: 0));
      await t.pump();
      expect(t.takeAnnouncements(), isEmpty);
      seconds = 33;
      location.events.add(fix(33, 30, 0, speed: 0));
      await t.pumpAndSettle();
      expect(t.takeAnnouncements().single.message, contains('已繼續錄製'));
      expect(find.text('台階'), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('錄製時間 0 分 16 秒')), findsOneWidget);
      await tap('結束並保存');
      expect(t.takeAnnouncements().single.message, contains('資料齊備可試行'));
      expect(speech.spoken, isEmpty);
    },
  );

  testWidgets(
    'English large text keeps pause recovery and save reachable after cancellation and timeout',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 568);
      addTearDown(t.view.reset);
      final location = TestLocation(), speech = RecordingSpeaker();
      addTearDown(location.events.close);
      var seconds = 0;
      await t.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: OutdoorRecordingPage(
            settings: AppSettings.memory(language: AppLanguage.english),
            location: location,
            speaker: speech,
            clock: () => elapsed(seconds),
            wallClock: () => at(seconds),
          ),
        ),
      );
      await t.pump();
      Future<void> tap(String label) async {
        final target = find.text(label);
        await t.ensureVisible(target);
        await t.pumpAndSettle();
        await t.tap(target);
        await t.pumpAndSettle();
      }

      for (seconds = 0; seconds <= 15; seconds++) {
        location.events.add(fix(seconds, seconds * 2, 0));
      }
      await t.pump();
      await tap('Pause');
      await tap('Resume in place');
      await tap('Cancel check');
      expect(location.stops, 2);
      await tap('Resume in place');
      seconds += 15;
      await t.pump(const Duration(seconds: 15));
      await t.pumpAndSettle();
      expect(speech.spoken.last, contains('Still paused'));
      expect(location.stops, 3);
      expect(location.awake.last, isFalse);
      await tap('Finish and save');
      expect(speech.spoken.last, contains('Ready to trial'));
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'an expired pause reference warns before splitting and after a background return',
    (t) async {
      final location = TestLocation();
      addTearDown(location.events.close);
      var seconds = 0;
      await t.pumpWidget(
        MaterialApp(
          home: OutdoorRecordingPage(
            settings: AppSettings.memory(),
            location: location,
            speaker: NullSpeaker(),
            clock: () => elapsed(seconds),
            wallClock: () => at(seconds),
          ),
        ),
      );
      await t.pump();
      location.events.add(fix(0, 0, 0));
      await t.pump();
      seconds = 6;
      await t.pump(const Duration(seconds: 6));
      await t.tap(find.text('暫停'));
      await t.pump();
      seconds = 14;
      await t.pump(const Duration(seconds: 8));
      expect(find.bySemanticsLabel(RegExp('錄製時間 0 分 6 秒')), findsOneWidget);
      expect(location.stops, 1);
      expect(find.textContaining('繼續只可存草稿'), findsOneWidget);
      expect(find.text('結束並保存'), findsOneWidget);
      await t.tap(find.text('繼續錄草稿'));
      await t.pump();
      expect(location.starts, 2);
      seconds = 15;
      location.events.add(fix(15, 50, 0));
      await t.pump();
      expect(find.bySemanticsLabel(RegExp('軌跡點 2')), findsOneWidget);
      expect(find.textContaining('未能重行'), findsOneWidget);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await t.pump();
      expect(location.stops, 2);
      seconds = 16;
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(location.starts, 3);
      expect(find.textContaining('等緊新鮮'), findsOneWidget);
      location.events.add(fix(15, 50, 0));
      await t.pump();
      expect(find.bySemanticsLabel(RegExp('軌跡點 2')), findsOneWidget);
      seconds = 17;
      location.events.add(fix(17, 150, 0));
      await t.pump();
      expect(find.bySemanticsLabel(RegExp('累計距離 0 米')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('軌跡點 3')), findsOneWidget);
      expect(find.textContaining('未能重行'), findsOneWidget);
      await t.tap(find.text('結束並保存'));
      await t.pump();
      expect(find.textContaining('軌跡有缺口'), findsOneWidget);
      expect(find.textContaining('未能重行'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      await t.pump();
      expect(location.awake.last, isFalse);
    },
  );
  testWidgets(
    'large text keeps map visible and landmark controls reachable on a small phone',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 568);
      addTearDown(t.view.reset);
      final location = TestLocation();
      addTearDown(location.events.close);
      await t.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: OutdoorRecordingPage(
            settings: AppSettings.memory(),
            location: location,
            speaker: NullSpeaker(),
            clock: () => elapsed(1),
            wallClock: () => at(1),
          ),
        ),
      );
      await t.pump();
      location.events.add(fix(1, 0, 0));
      await t.pump();
      final mapBounds = t.getRect(find.byType(OutdoorRecordingMap));
      expect(mapBounds.height, greaterThan(150));
      final mark = find.text('向右繞過');
      await t.ensureVisible(mark);
      await t.pumpAndSettle();
      await t.tap(mark);
      await t.pumpAndSettle();
      expect(find.text('已加路標，向右繞過。'), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'iPhone map follows trusted fixes, inline marks and recording gaps',
    (t) async {
      final changes = captureRecordingMap();
      final location = TestLocation();
      addTearDown(location.events.close);
      var seconds = 0;
      await t.pumpWidget(
        MaterialApp(
          home: OutdoorRecordingPage(
            settings: AppSettings.memory(),
            location: location,
            speaker: NullSpeaker(),
            clock: () => elapsed(seconds),
            wallClock: () => at(seconds),
          ),
        ),
      );
      await t.pump();
      Future<void> go(int time, int east, {double accuracy = 4}) async {
        seconds = time;
        location.events.add(fix(time, east, 0, accuracy: accuracy));
        await t.pumpAndSettle();
      }

      await go(0, 0, accuracy: 48);
      expect(find.byType(UiKitView), findsNothing);
      expect(find.bySemanticsLabel('地圖，目前位置未能確認。'), findsOneWidget);
      await go(1, 0);
      expect(find.byType(UiKitView), findsOneWidget);
      expect(changes.single['position']['accuracy'], 4);
      expect(changes.single['segments'], hasLength(1));
      await go(2, 1);
      expect(changes.last['position']['longitude'], metres(1, 0).longitude);
      expect(changes.last.containsKey('segments'), isFalse);
      final unchanged = changes.length;
      await t.pump(const Duration(seconds: 1));
      expect(changes.length, unchanged);
      await t.tap(find.text('台階'));
      await t.pumpAndSettle();
      expect(changes.last['marks'].single['label'], '台階');
      await t.tap(find.text('撤銷'));
      await t.pumpAndSettle();
      expect(changes.last['marks'], isEmpty);
      await go(3, 100, accuracy: 35);
      expect(changes.last, {'position': null});
      expect(find.bySemanticsLabel('地圖，目前位置未能確認。'), findsOneWidget);
      await t.tap(find.text('台階'));
      await t.pumpAndSettle();
      expect(find.textContaining('未能標記位置'), findsOneWidget);
      await go(4, 100);
      expect(changes.last['segments'], hasLength(2));
      await t.tap(find.text('暫停'));
      await t.pumpAndSettle();
      expect(changes.last, {'position': null});
      expect(find.byType(UiKitView), findsOneWidget);
      expect(location.starts, 1);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  for (final authorized in [true, false]) {
    testWidgets(
      'recorded replay camera and fresh repeat (authorized: $authorized)',
      (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(430, 932);
        addTearDown(t.view.reset);
        final location = TestLocation(), speech = RecordingSpeaker();
        final camera = camera_fixture.Camera();
        addTearDown(location.events.close);
        var time = 0, starts = 0;
        final track = cornerRoute();
        final store = TestStore()..writes = 1;
        await store.save('outdoor', '實錄路線', track);
        final settings = AppSettings.memory();
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: OutdoorRouteList(
                settings: settings,
                openStore: () async => store,
                replayBuilder: (snapshot) => OutdoorReplayPage(
                  settings: settings,
                  location: location,
                  speaker: speech,
                  clock: () => elapsed(time),
                  wallClock: () => at(time),
                  snapshot: snapshot,
                  visionFactory: () {
                    starts++;
                    return camera;
                  },
                  preview: const SizedBox(key: ValueKey('live-replay-preview')),
                ),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        await t.tap(find.text('實錄路線'));
        await t.pumpAndSettle();
        expect(starts, 0);
        await t.tap(find.text('開始重行'));
        await t.pump();
        expect(starts, 1);
        camera.ready.complete(
          VisionSourceStatus(
            ok: authorized,
            message: authorized ? '辨識中' : '請在系統設定允許相機。',
          ),
        );
        await t.pumpAndSettle();
        if (authorized) {
          expect(
            find.byKey(const ValueKey('live-replay-preview')),
            findsOneWidget,
          );
          camera.events.add(
            const VisionFrame(
              detections: [
                Detection(id: 7, score: .95, cx: .5, cy: .5, w: .2, h: .2),
              ],
              inferenceMs: 2,
              frameWidth: 100,
              frameHeight: 100,
            ),
          );
          await t.pumpAndSettle();
          expect(speech.spoken, contains('畫面中央，垃圾桶'));
        } else {
          expect(speech.spoken.last, contains('允許相機'));
          expect(
            find.byKey(const ValueKey('live-replay-preview')),
            findsNothing,
          );
        }
        Future<void> go(int second, int x, int y, double course) async {
          time = second;
          location.events.add(fix(second, x, y, course: course));
          await t.pumpAndSettle();
        }

        await go(1, 0, 0, 90);
        await go(5, 8, 0, 90);
        await go(11, 22, 0, 90);
        final repeat = find.text('重聽下一步');
        await t.tap(repeat);
        await t.pumpAndSettle();
        expect(speech.spoken.last, contains('米後左轉'));
        await go(17, 30, 5, 0);
        await t.tap(repeat);
        await t.pumpAndSettle();
        expect(speech.spoken.last, isNot(contains('左轉')));
        time = 27;
        await t.tap(repeat);
        await t.pumpAndSettle();
        expect(speech.spoken.last, contains('定位暫時不足'));
        if (authorized) {
          await t.tap(find.byKey(const ValueKey('navigation-help')));
          await t.pumpAndSettle();
          expect(find.textContaining('目前沒有可用的緊急聯絡人'), findsOneWidget);
          expect(camera.disposed, 1);
          expect(location.stops, 1);
          await t.tap(find.text('關閉求助'));
          await t.pumpAndSettle();
          expect(find.text('繼續重行'), findsOneWidget);
        }
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        await t.pumpAndSettle();
        expect(camera.disposed, 1);
        expect(location.stops, 1);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await t.pumpAndSettle();
        expect(starts, 1);
      },
    );
  }

  testWidgets(
    'check facing uses a fresh upright heading and withdraws late or expired readings',
    (t) async {
      final location = TestLocation(), speech = RecordingSpeaker();
      addTearDown(location.events.close);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('hk.pathguide/navigation');
      var seconds = 0;
      final response = Completer<Object?>();
      final calls = <String>[];
      var checks = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method != 'checkStartHeading') return null;
        checks++;
        if (checks == 4) return await response.future;
        return {
          'degrees': checks == 1 ? 0.0 : 90.0,
          'sampledAtMillis': at(checks == 3 ? 0 : seconds)
              .millisecondsSinceEpoch,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final store = TestStore()..writes = 1;
      final snapshot = await store.save('start', '向東', cornerRoute());
      await t.pumpWidget(
        MaterialApp(
          home: OutdoorReplayPage(
            snapshot: snapshot,
            settings: AppSettings.memory(),
            location: location,
            speaker: speech,
            clock: () => elapsed(seconds),
            wallClock: () => at(seconds),
          ),
        ),
      );
      await t.tap(find.text('開始重行'));
      await t.pumpAndSettle();
      final check = find.text('核對起步方向');
      expect(check, findsNothing);
      seconds = 2;
      location.events.add(fix(2, 0, 0, speed: 0));
      await t.pumpAndSettle();
      expect(speech.spoken.last, contains('企定'));
      expect(check, findsOneWidget);
      expect(calls, isEmpty);
      await t.tap(check);
      await t.pumpAndSettle();
      expect(speech.spoken.last, contains('原地向右'));
      expect(find.textContaining('已對上實錄軌跡'), findsNothing);
      await t.tap(check);
      await t.pumpAndSettle();
      expect(speech.spoken.last, contains('鏡頭大致對準'));
      await t.tap(check);
      await t.pumpAndSettle();
      expect(speech.spoken.last, contains('未能確認'));
      await t.tap(check);
      await t.pump();
      seconds = 3;
      location.events.add(fix(3, 0, 0, accuracy: 30));
      await t.pump();
      response.complete({
        'degrees': 180.0,
        'sampledAtMillis': at(3).millisecondsSinceEpoch,
      });
      await t.pumpAndSettle();
      expect(calls.last, 'cancelStartHeading');
      expect(speech.spoken.last, contains('定位暫時不足'));
      expect(speech.spoken.join(), isNot(contains('原地向左')));
      expect(check, findsNothing);
      expect(find.textContaining('原地向右'), findsNothing);
    },
  );

  testWidgets(
    'start notes are available before GPS or camera and later marks are excluded',
    (t) async {
      final location = TestLocation(), speech = RecordingSpeaker();
      addTearDown(location.events.close);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final methods = <String>[];
      final playing = Completer<void>();
      messenger.setMockMethodCallHandler(RouteNoteAudio.channel, (call) async {
        methods.add(call.method);
        if (call.method == 'play') await playing.future;
        if (call.method == 'cancel' && !playing.isCompleted) playing.complete();
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(RouteNoteAudio.channel, null),
      );
      final start = OutdoorPoint(metres(0, 0), at(0), 3, 0);
      final track = cornerRoute(
        marks: [
          OutdoorMark(
            kind: OutdoorMarkKind.text,
            point: start,
            segment: 0,
            pointIndex: 0,
            text: '背向閘口，右手邊有扶手',
          ),
          OutdoorMark(
            kind: OutdoorMarkKind.audio,
            point: start,
            segment: 0,
            pointIndex: 0,
            audio: RouteAudioNote.fromBytes(syntheticNoteWav()),
          ),
          OutdoorMark(
            kind: OutdoorMarkKind.text,
            point: OutdoorPoint(metres(9, 0), at(4), 3, 1),
            segment: 0,
            pointIndex: 0,
            text: '下一個轉角',
          ),
        ],
      );
      final store = TestStore()..writes = 1;
      final snapshot = await store.save(
        'start',
        '有起點線索',
        OutdoorTrack.fromMap(track.toMap()),
      );
      await t.pumpWidget(
        MaterialApp(
          home: OutdoorReplayPage(
            snapshot: snapshot,
            settings: AppSettings.memory(),
            location: location,
            speaker: speech,
            clock: () => elapsed(1),
            wallClock: () => at(1),
          ),
        ),
      );
      expect(find.text('背向閘口，右手邊有扶手'), findsOneWidget);
      expect(find.text('下一個轉角'), findsNothing);
      await t.tap(find.text('讀出起點線索'));
      await t.pumpAndSettle();
      expect(speech.spoken.last, contains('背向閘口'));
      await t.tap(find.text('播放起點錄音'));
      await t.pump();
      expect(methods, ['play']);
      expect(location.starts, 0);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await t.pump();
      expect(methods.last, 'cancel');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(location.starts, 0);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'saved route guides, reads marks and withholds arrival until confirmed',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(430, 932);
      addTearDown(t.view.reset);
      final location = TestLocation(), speech = RecordingSpeaker();
      addTearDown(location.events.close);
      final wave = RouteAudioNote.fromBytes(syntheticNoteWav());
      final playing = Completer<void>();
      final messages = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(RouteNoteAudio.channel, (call) async {
        messages.add(call);
        if (call.method == 'play') await playing.future;
        if (call.method == 'cancel' && !playing.isCompleted) playing.complete();
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(RouteNoteAudio.channel, null),
      );
      final point = OutdoorPoint(metres(10, 0), at(5), 3, 1.4);
      final track = cornerRoute(
        marks: [
          OutdoorMark(
            kind: OutdoorMarkKind.text,
            point: point,
            segment: 0,
            pointIndex: 1,
            text: '入口旁有長椅',
          ),
          OutdoorMark(
            kind: OutdoorMarkKind.audio,
            point: point,
            segment: 0,
            pointIndex: 1,
            audio: wave,
          ),
        ],
      );
      var seconds = 0;
      await t.pumpWidget(
        MaterialApp(
          home: OutdoorReplayPage(
            visionFactory: () => camera_fixture.Camera()
              ..ready.complete(
                const VisionSourceStatus(ok: false, message: '相機未開啟。'),
              ),
            settings: AppSettings.memory(),
            location: location,
            speaker: speech,
            clock: () => elapsed(seconds),
            wallClock: () => at(seconds),
            snapshot: RouteSnapshot(
              RouteDocument(
                id: 'outdoor-test',
                name: '轉角試行',
                buildingId: 'outdoor',
                nodes: const [],
                edges: const [],
                source: RouteContentSource.outdoor,
                outdoor: track,
              ),
              1,
              true,
              'fixture',
            ),
          ),
        ),
      );
      await t.tap(find.text('開始重行'));
      await t.pump();
      Future<void> go(
        int time,
        int x,
        int y, {
        double? course,
        double accuracy = 3,
      }) async {
        seconds = time;
        location.events.add(
          fix(time, x, y, course: course, accuracy: accuracy),
        );
        await t.pump();
      }

      await go(1, 22, 0);
      expect(find.textContaining('未喺錄製起點'), findsOneWidget);
      await go(2, 0, 0);
      await go(5, 8, 0, course: 90);
      expect(find.text('入口旁有長椅'), findsOneWidget);
      expect(speech.spoken.last, contains('文字、錄音'));
      await t.tap(find.text('播放錄音備註'));
      await t.pump();
      expect(messages.last.method, 'play');
      await go(6, 8, 0, accuracy: 29);
      expect(messages.last.method, 'cancel');
      expect(find.text('入口旁有長椅'), findsNothing);
      expect(find.textContaining('定位暫時不足'), findsOneWidget);
      await go(11, 22, 0, course: 90);
      expect(find.textContaining('米後左轉'), findsOneWidget);
      await go(17, 30, 5, course: 0);
      await go(23, 30, 19, course: 0);
      await go(25, 30, 24, course: 0);
      expect(find.textContaining('定位未能分辨入口'), findsOneWidget);
      expect(speech.spoken, isNot(contains(contains('確認到達'))));
      expect(find.text('我已核對終點，結束重行'), findsNothing);
      await go(27, 30, 29);
      await t.tap(find.text('我已核對終點，結束重行'));
      await t.pump();
      expect(speech.spoken.last, '你已確認到達，重行結束。');
      expect(location.stops, 1);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );
  testWidgets(
    'recording saves text and on-demand audio at the captured position',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(430, 932);
      addTearDown(t.view.reset);
      captureRecordingMap();
      final wave = syntheticNoteWav();
      final methods = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(RouteNoteAudio.channel, (call) async {
        methods.add(call.method);
        return switch (call.method) {
          'start' => 10000,
          'finish' => wave,
          _ => null,
        };
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(RouteNoteAudio.channel, null),
      );
      final location = TestLocation(), store = TestStore()..writes = 1;
      addTearDown(location.events.close);
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => TextButton(
              onPressed: () => Navigator.push<String>(
                ctx,
                MaterialPageRoute(
                  builder: (_) => OutdoorRecordingPage(
                    settings: AppSettings.memory(),
                    location: location,
                    speaker: NullSpeaker(),
                    clock: () => elapsed(0),
                    wallClock: () => at(0),
                    openStore: () async => store,
                  ),
                ),
              ),
              child: const Text('Open recorder'),
            ),
          ),
        ),
      );
      Future<void> tap(String label) async {
        final target = find.text(label).last;
        await t.ensureVisible(target);
        await t.tap(target);
        await t.pumpAndSettle();
      }

      await tap('Open recorder');
      location.events.add(fix(0, 0, 0, speed: null));
      await t.pump();
      await tap('文字');
      await t.enterText(find.byType(TextField), '台階旁有欄杆');
      await tap('加文字路標');
      await tap('錄音');
      expect(methods, isEmpty);
      await tap('開始錄音');
      expect(methods, ['start']);
      await tap('停止錄音');
      expect(methods, contains('finish'));
      await tap('套用錄音');
      expect(find.bySemanticsLabel(RegExp('路標 2')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('軌跡點 1')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('累計距離 0 米')), findsOneWidget);
      await tap('結束並保存');
      await t.enterText(find.byType(TextField), '備註路線');
      await tap('保存路線');
      final marks = store.snapshot!.document.outdoor!.marks;
      expect(marks.first.text, '台階旁有欄杆');
      expect(marks.last.audio!.bytes, orderedEquals(wave));
      expect(marks.map((m) => m.pointIndex), [0, 0]);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
