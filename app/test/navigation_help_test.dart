import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/account/account_ui.dart';
import 'package:pathguide/l10n/app_language.dart';
import 'package:pathguide/navigation/navigation_help.dart';
import 'package:pathguide/navigation/navigation_models.dart';
import 'package:pathguide/navigation/navigation_page.dart';
import 'package:pathguide/settings/app_settings.dart';

import 'navigation_phase_b_test.dart' show controller;
import 'navigation_test.dart' as fixture;
import 'support/fake_accounts.dart';

void main() {
  final help = find.byKey(const ValueKey('navigation-help'));
  final call = find.byKey(const ValueKey('navigation-call-contact'));
  late AccountFixture f;
  setUp(() {
    f = AccountFixture();
    f.controller;
  });
  tearDown(() async {
    f.controller.dispose();
    await f.auth.stream.close();
  });

  Future<void> signIn() async {
    f.repository.profiles.add('alice');
    f.repository.contacts['alice'] = sampleContact;
    await f.controller.signIn(acceptTerms: true);
    expect(f.controller.canCallContact, isTrue);
  }

  testWidgets(
    'pause and close without calling, then explicitly open the system dialler',
    (t) async {
      await signIn();
      final gps = fixture.Services();
      final nav = controller(gps);
      await nav.select(fixture.place());
      await nav.start();
      await t.pumpWidget(
        AccountScope(
          controller: f.controller,
          child: MaterialApp(
            home: Scaffold(
              body: NavigationPage(
                settings: AppSettings.memory(),
                controller: nav,
                speaker: fixture.RecordingNavigationSpeaker(),
                speech: fixture.SilentSpeech(),
                mapBuilder: (_, _) => const SizedBox(),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.byTooltip('暫停導航並求助'), findsOneWidget);
      await t.tap(help);
      await t.pumpAndSettle();
      expect(nav.state, NavigationState.paused);
      expect(gps.awake, isFalse);
      expect(find.text(sampleContact.phone), findsOneWidget);
      expect(
        find.bySemanticsLabel('聯絡 媽媽，電話 ${sampleContact.phone}，開啟系統撥號'),
        findsOneWidget,
      );
      expect(f.dialer.calls, isEmpty);
      await t.tap(find.text('關閉求助'));
      await t.pumpAndSettle();
      expect(nav.state, NavigationState.paused);
      expect(f.dialer.calls, isEmpty);
      await t.tap(help);
      await t.pumpAndSettle();
      await t.tap(call);
      await t.pumpAndSettle();
      expect(f.dialer.calls, [sampleContact]);
      expect(find.textContaining('已交由系統'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      await gps.stream.close();
    },
  );

  Future<void> open(WidgetTester t, {bool english = false}) async {
    await t.pumpWidget(
      AccountScope(
        controller: f.controller,
        child: MaterialApp(
          builder: (context, child) => AppLanguageScope(
            language: english ? AppLanguage.english : AppLanguage.chinese,
            child: child!,
          ),
          home: Scaffold(
            body: NavigationHelpButton(
              pause: () {},
              resumeHint: '關閉求助後，按「繼續導航」重新定位。',
            ),
          ),
        ),
      ),
    );
    await t.tap(help);
    await t.pumpAndSettle();
  }

  testWidgets(
    'dialler failure allows retry and account changes hide the previous target',
    (t) async {
      await signIn();
      f.dialer.available = false;
      await open(t);
      await t.tap(call);
      await t.pumpAndSettle();
      expect(find.textContaining('未能開啟撥號'), findsOneWidget);
      final oldAction = t.widget<FilledButton>(call).onPressed!;
      f.auth.switchTo(bob);
      oldAction();
      await t.pumpAndSettle();
      expect(find.text(sampleContact.phone), findsNothing);
      expect(call, findsNothing);
      expect(find.textContaining('帳號或聯絡人已更改'), findsOneWidget);
      expect(f.dialer.calls, hasLength(1));
    },
  );

  testWidgets('guest receives English fallback without a dial action', (
    t,
  ) async {
    await open(t, english: true);
    expect(find.textContaining('No emergency contact'), findsOneWidget);
    expect(find.text('Close help'), findsOneWidget);
    expect(call, findsNothing);
    expect(f.dialer.calls, isEmpty);
  });
}
