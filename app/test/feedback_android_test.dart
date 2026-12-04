// Android 本機回饋儲存（feedback_v1）契約測試：
// Android 沒有 iOS 的 hk.pathguide/route_storage 通道，FeedbackStore.open()
// 必須放在 App 私有目錄 feedback_v1（allowBackup=false），不得呼叫 iOS 通道。

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/feedback/feedback_store.dart';
import 'package:pathguide/route_memory/route_file_policy.dart';
import 'package:pathguide/route_memory/route_platform_profile.dart';

import 'encrypted_route_store_test.dart' show MemoryRouteVault;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => RoutePlatform.debugAndroid = null);

  test(
    'Android opens feedback_v1 in private support directory without touching iOS route_storage channel',
    () async {
      RoutePlatform.debugAndroid = true;

      var routeStorageChannelCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(RouteFilePolicy.channel, (
            MethodCall call,
          ) async {
            routeStorageChannelCalls++;
            throw PlatformException(code: 'unexpected_ios_channel');
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(RouteFilePolicy.channel, null);
      });

      final supportDir = await Directory.systemTemp.createTemp(
        'pg-feedback-android-',
      );
      addTearDown(() => supportDir.delete(recursive: true));

      final vault = MemoryRouteVault();
      Future<FeedbackStore> openAndroid() => FeedbackStore.open(
        vault: vault,
        androidSupportDirectory: () async => supportDir,
      );

      final draft = FeedbackDraft(
        feedbackId(),
        'dailyVision',
        DateTime.utc(2026, 12, 4),
        [
          {'kind': 'detection', 'summary': 'door'},
        ],
      );
      final store = await openAndroid();
      expect(routeStorageChannelCalls, 0);
      expect(store.files, isNull);
      expect(
        store.directory.path.replaceAll('\\', '/'),
        endsWith('/feedback_v1'),
      );

      await store.save(draft);
      expect(
        await File('${supportDir.path}/feedback_v1/catalog.enc').exists(),
        isTrue,
      );
      final reopened = await openAndroid();
      expect((await reopened.list()).single.id, draft.id);
      expect(routeStorageChannelCalls, 0);
    },
  );
}
