import 'dart:async';
import 'dart:io';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/feedback/feedback_page.dart';
import 'package:pathguide/feedback/feedback_store.dart';
import 'package:pathguide/feedback/firebase_feedback_transport.dart';
import 'package:pathguide/settings/app_settings.dart';

import 'encrypted_route_store_test.dart' show MemoryRouteVault;

Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 70 && finder.evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
  expect(finder, findsOneWidget);
}

void main() {
  const validId = '0123456789abcdef0123456789abcdef';

  group('default-closed gate', () {
    test('FEEDBACK_UPLOAD_ENABLED defaults to false and stays closed', () async {
      expect(feedbackUploadEnabled, isFalse);
      expect(defaultFeedbackTransport(), isNull);
      expect(defaultFeedbackTransport(enabled: true), isNotNull);

      var invoked = 0;
      final transport = FirebaseFeedbackTransport(
        invoker: (name, payload) async {
          invoked++;
          return {'feedbackId': payload['feedbackId'], 'status': 'received'};
        },
      );
      expect(transport.enabled, isFalse);
      expect(transport.region, 'asia-east2');

      final directory = await Directory.systemTemp.createTemp(
        'pg-feedback-closed-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final store = await FeedbackStore.open(
        root: directory,
        vault: MemoryRouteVault(),
      );
      final draft = FeedbackDraft(
        validId,
        'dailyVision',
        DateTime.utc(2026, 12, 20, 14, 0),
        const [
          {'kind': 'started', 'text': 'door ahead'},
        ],
      );
      await store.save(draft);

      expect(await store.send(draft, transport.send), isFalse);
      expect(invoked, 0);
      expect((await store.list()).single.sent, isFalse);
    });
  });

  group('payload contract', () {
    test(
      'maps draft fields, optional attachments, and legacy modes to feedback_intake.js schema',
      () async {
        String? calledName;
        Map<String, Object?>? sentPayload;

        final transport = FirebaseFeedbackTransport(
          enabled: true,
          invoker: (name, payload) async {
            calledName = name;
            sentPayload = payload;
            return {'feedbackId': payload['feedbackId'], 'status': 'received'};
          },
        );

        final savedAt = DateTime.parse('2026-12-20T22:15:00+08:00');
        final draft = FeedbackDraft(
          validId,
          'recognition',
          savedAt,
          const [
            {'kind': 'started', 'text': '前面有門', 'lat': 22.3, 'lng': 114.1},
          ],
          photo: '/9j/4AAQSkZJRg==',
          audio: 'UklGRiQAAABXQVZF',
        );

        expect(await transport.send(draft), isTrue);
        expect(calledName, submitFeedbackCallableName);
        expect(sentPayload, {
          'feedbackId': validId,
          'mode': 'dailyVision',
          'savedAt': savedAt.toUtc().toIso8601String(),
          'events': const [
            {'kind': 'started', 'text': '前面有門', 'lat': 22.3, 'lng': 114.1},
          ],
          'photoBase64': '/9j/4AAQSkZJRg==',
          'audioBase64': 'UklGRiQAAABXQVZF',
        });
      },
    );

    test('omits photoBase64 and audioBase64 when absent or empty', () {
      final draft = FeedbackDraft(
        validId,
        'outdoorNavigation',
        DateTime.utc(2026, 12, 20, 14, 0),
        const [],
        photo: '',
        audio: null,
      );

      final payload = FirebaseFeedbackTransport.buildPayload(draft);
      expect(payload['mode'], 'outdoorReplay');
      expect(payload.containsKey('photoBase64'), isFalse);
      expect(payload.containsKey('audioBase64'), isFalse);
    });

    test('normalizes all supported modes and rejects invalid mode or id', () {
      expect(normalizeFeedbackMode('dailyVision'), 'dailyVision');
      expect(normalizeFeedbackMode('recognition'), 'dailyVision');
      expect(normalizeFeedbackMode('outdoorReplay'), 'outdoorReplay');
      expect(normalizeFeedbackMode('outdoorNavigation'), 'outdoorReplay');
      expect(normalizeFeedbackMode('indoorReplay'), 'indoorReplay');
      expect(normalizeFeedbackMode('mall'), 'mall');
      expect(normalizeFeedbackMode('unknownMode'), isNull);

      final badIdDraft = FeedbackDraft(
        'not-32-hex',
        'dailyVision',
        DateTime.utc(2026, 12, 20),
        const [],
      );
      expect(
        () => FirebaseFeedbackTransport.buildPayload(badIdDraft),
        throwsA(
          isA<FeedbackTransportException>().having(
            (e) => e.code,
            'code',
            'invalid-argument',
          ),
        ),
      );

      final badModeDraft = FeedbackDraft(
        validId,
        'unsupported',
        DateTime.utc(2026, 12, 20),
        const [],
      );
      expect(
        () => FirebaseFeedbackTransport.buildPayload(badModeDraft),
        throwsA(
          isA<FeedbackTransportException>().having(
            (e) => e.code,
            'code',
            'invalid-argument',
          ),
        ),
      );
    });
  });

  group('verification, error mapping, and idempotent retry', () {
    test(
      'mismatched feedbackId or unverified status keeps draft pending, then verified retry marks sent',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'pg-feedback-verify-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final store = await FeedbackStore.open(
          root: directory,
          vault: MemoryRouteVault(),
        );
        final draft = FeedbackDraft(
          validId,
          'mall',
          DateTime.utc(2026, 12, 20, 14, 5),
          const [
            {'kind': 'navigation', 'segment': 3},
          ],
        );
        await store.save(draft);

        final sentIds = <String>[];
        final responses = <dynamic>[
          {'feedbackId': 'ffffffffffffffffffffffffffffffff', 'status': 'received'},
          {'feedbackId': validId, 'status': 'allocated'},
          'unexpected-non-map',
          {'feedbackId': validId, 'status': 'received'},
        ];
        final transport = FirebaseFeedbackTransport(
          enabled: true,
          invoker: (name, payload) async {
            sentIds.add(payload['feedbackId'] as String);
            return responses.removeAt(0);
          },
        );

        // Attempt 1: mismatched feedbackId
        expect(await store.send(draft, transport.send), isFalse);
        expect((await store.list()).single.sent, isFalse);

        // Attempt 2: unverified status
        expect(await store.send(draft, transport.send), isFalse);
        expect((await store.list()).single.sent, isFalse);

        // Attempt 3: malformed response
        expect(await store.send(draft, transport.send), isFalse);
        expect((await store.list()).single.sent, isFalse);

        // Attempt 4: verified receipt marks sent
        expect(await store.send(draft, transport.send), isTrue);
        expect((await store.list()).single.sent, isTrue);

        // Attempt 5: already sent in store -> does not re-invoke backend
        expect(await store.send(draft, transport.send), isTrue);
        expect(sentIds, [validId, validId, validId, validId]);
      },
    );

    test(
      'maps server and transport errors cleanly without leaking raw internals and preserves draft',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'pg-feedback-errors-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final store = await FeedbackStore.open(
          root: directory,
          vault: MemoryRouteVault(),
        );
        final draft = FeedbackDraft(
          validId,
          'indoorReplay',
          DateTime.utc(2026, 12, 20, 14, 10),
          const [
            {'kind': 'started', 'text': 'turn left'},
          ],
        );
        await store.save(draft);

        final failures = <Object>[
          FirebaseFunctionsException(
            code: 'resource-exhausted',
            message: 'RAW_INTERNAL_QUOTA_STACK_TRACE_SECRET',
          ),
          TimeoutException('socket hangup 10.0.0.1:443'),
          StateError('RAW_UNHANDLED_INTERNAL_ERROR'),
        ];

        final transport = FirebaseFeedbackTransport(
          enabled: true,
          invoker: (name, payload) async {
            if (failures.isNotEmpty) throw failures.removeAt(0);
            return {'feedbackId': payload['feedbackId'], 'status': 'received'};
          },
        );

        // 1. FirebaseFunctionsException -> mapped code, no raw message leaked
        await expectLater(
          store.send(draft, transport.send),
          throwsA(
            isA<FeedbackTransportException>()
                .having((e) => e.code, 'code', 'resource-exhausted')
                .having(
                  (e) => e.toString(),
                  'toString',
                  isNot(contains('RAW_INTERNAL_QUOTA_STACK_TRACE_SECRET')),
                ),
          ),
        );
        expect((await store.list()).single.sent, isFalse);

        // 2. TimeoutException -> deadline-exceeded, no raw IP leaked
        await expectLater(
          store.send(draft, transport.send),
          throwsA(
            isA<FeedbackTransportException>()
                .having((e) => e.code, 'code', 'deadline-exceeded')
                .having(
                  (e) => e.toString(),
                  'toString',
                  isNot(contains('10.0.0.1')),
                ),
          ),
        );
        expect((await store.list()).single.sent, isFalse);

        // 3. Unknown error -> unavailable, no raw error leaked
        await expectLater(
          store.send(draft, transport.send),
          throwsA(
            isA<FeedbackTransportException>()
                .having((e) => e.code, 'code', 'unavailable')
                .having(
                  (e) => e.toString(),
                  'toString',
                  isNot(contains('RAW_UNHANDLED_INTERNAL_ERROR')),
                ),
          ),
        );
        expect((await store.list()).single.sent, isFalse);

        // 4. Retry succeeds with same draft ID
        expect(await store.send(draft, transport.send), isTrue);
        expect((await store.list()).single.sent, isTrue);
      },
    );

    testWidgets(
      'FeedbackPage surfaces clean FeedbackTransportException message and keeps draft pending',
      (tester) async {
        final settings = AppSettings.memory(language: AppLanguage.english);
        final vault = MemoryRouteVault();
        late Directory root;
        await tester.runAsync(() async {
          root = await Directory.systemTemp.createTemp(
            'pg-feedback-page-err-',
          );
        });
        addTearDown(() => root.delete(recursive: true));
        Future<FeedbackStore> open() =>
            FeedbackStore.open(root: root, vault: vault);

        await tester.runAsync(() async {
          final store = await open();
          await store.save(
            FeedbackDraft(
              validId,
              'dailyVision',
              DateTime.utc(2026, 12, 20, 14, 20),
              const [
                {'kind': 'started', 'text': 'stairs ahead'},
              ],
            ),
          );
        });

        final transport = FirebaseFeedbackTransport(
          enabled: true,
          invoker: (name, payload) async {
            throw FirebaseFunctionsException(
              code: 'resource-exhausted',
              message: 'SECRET_STACK_DETAIL',
            );
          },
        );

        await tester.pumpWidget(
          MaterialApp(
            home: FeedbackPage(
              settings: settings,
              openStore: open,
              transport: transport.send,
            ),
          ),
        );

        final pending = find.text('Pending.');
        await _waitFor(tester, pending);
        await tester.tap(pending);
        await tester.pumpAndSettle();

        final send = find.text('Review and send');
        await tester.ensureVisible(send);
        await tester.tap(send);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Confirm'));

        await _waitFor(
          tester,
          find.text('Daily feedback limit reached. Please try again tomorrow.'),
        );
        expect(find.textContaining('SECRET_STACK_DETAIL'), findsNothing);
        expect(pending, findsOneWidget);

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 4));
      },
    );
  });
}
