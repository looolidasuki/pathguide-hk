import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/mall/mall_map.dart';
import 'package:pathguide/mall/mall_record_dialogs.dart';
import 'package:pathguide/settings/app_settings.dart';

void main() {
  for (final language in AppLanguage.values) {
    testWidgets('recording describes the photo facing in ${language.name}', (
      tester,
    ) async {
      final settings = AppSettings.memory(language: language);
      addTearDown(settings.dispose);
      final english = language == AppLanguage.english;
      MallPointEntry? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  result = await showDialog<MallPointEntry>(
                    context: context,
                    builder: (_) => MallPointDialog(
                      settings: settings,
                      kind: MallPointKind.start,
                      nodes: const [],
                      shops: const [],
                      photoLabels: const ['A', 'B'],
                      nearbySignLabels: const [],
                    ),
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      final facing = english ? 'Left of the photographed direction' : '拍攝方向左邊';
      expect(find.bySemanticsLabel(facing), findsOneWidget);
      expect(find.bySemanticsLabel(english ? 'turn left' : '左轉'), findsNothing);
      await tester.tap(find.bySemanticsLabel(facing));
      await tester.pumpAndSettle();
      await tester.tap(
        find.text(english ? 'Use “B” as position name' : '用「B」做位置名稱'),
      );
      await tester.pumpAndSettle();
      expect(result, isNull);
      await tester.tap(find.text(english ? 'Confirm and record' : '確認記低'));
      await tester.pumpAndSettle();
      expect(result?.facing, MallDirection.left);
      expect(result?.name, 'B');
      expect(result?.door, isNull);
    });
  }
}
