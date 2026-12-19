// Android 戶外實錄（F26）與商場同層搵舖（schema 10）平台移植契約測試。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/mall/mall_widgets.dart';
import 'package:pathguide/navigation/navigation_models.dart';
import 'package:pathguide/outdoor_routes/outdoor_recorder.dart';
import 'package:pathguide/outdoor_routes/outdoor_recording_map.dart';
import 'package:pathguide/route_memory/route_platform_profile.dart';
import 'package:pathguide/settings/app_settings.dart';
import 'package:pathguide/ui/app_shell.dart';

void main() {
  tearDown(() => RoutePlatform.debugAndroid = null);

  testWidgets('Android navigation hub exposes outdoor recording and mall shop navigation', (
    tester,
  ) async {
    RoutePlatform.debugAndroid = true;
    final settings = AppSettings.memory();
    await tester.pumpWidget(
      MaterialApp(
        home: AppShell(
          settings: settings,
          initialSection: AppSection.navigation,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('用已錄商場路網搵舖，或者由同行者錄路。'), findsOneWidget);
    await tester.tap(find.text('戶外導航'));
    await tester.pumpAndSettle();
    expect(find.text('錄製戶外路線'), findsOneWidget);
    expect(find.text('已錄戶外路線'), findsOneWidget);
  });

  testWidgets('default host test stays isolated without Android outdoor/mall entries', (
    tester,
  ) async {
    RoutePlatform.debugAndroid = false;
    final settings = AppSettings.memory();
    await tester.pumpWidget(
      MaterialApp(
        home: AppShell(
          settings: settings,
          initialSection: AppSection.navigation,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('室內導航目前先支援 iPhone。'), findsOneWidget);
    await tester.tap(find.text('戶外導航'));
    await tester.pumpAndSettle();
    expect(find.text('錄製戶外路線'), findsNothing);
    expect(find.text('已錄戶外路線'), findsNothing);
  });

  testWidgets('Android OutdoorRecordingMap renders offline CustomPaint canvas once GPS fix arrives', (
    tester,
  ) async {
    RoutePlatform.debugAndroid = true;
    final recorder = OutdoorRecorder();
    final t0 = DateTime.utc(2026, 12, 4, 4, 0, 0);
    recorder.fix(
      LocationFix(
        coordinate: const Coordinate(22.3045, 114.2528),
        accuracy: 6,
        receivedAt: Duration.zero,
        sampledAt: t0,
        speed: 0,
        speedAccuracy: 0.2,
      ),
      Duration.zero,
      t0,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 320,
            height: 240,
            child: OutdoorRecordingMap(recorder: recorder, english: false),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(
      find.byKey(const ValueKey('android-outdoor-recording-map')),
      findsOneWidget,
    );
    expect(find.byType(UiKitView), findsNothing);
  });

  testWidgets('MallPreview uses AndroidView on Android via routeCameraPreview', (
    tester,
  ) async {
    RoutePlatform.debugAndroid = true;
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: MallPreview())),
    );
    expect(find.byType(AndroidView), findsOneWidget);
    expect(find.byType(UiKitView), findsNothing);
  });
}
