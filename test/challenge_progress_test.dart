import 'dart:convert';

import 'package:five_more/features/challenges/challenge_models.dart';
import 'package:five_more/features/challenges/challenge_screen.dart';
import 'package:five_more/app/theme.dart';
import 'package:five_more/l10n/strings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ui_helpers.dart';

void main() {
  for (final (size, scale, lang, brightness) in [
    (const Size(320, 640), 2.0, 'ru', Brightness.light),
    (const Size(390, 844), 1.0, 'ru', Brightness.dark),
    (const Size(740, 360), 1.5, 'en', Brightness.light),
    (const Size(768, 1024), 1.3, 'en', Brightness.dark),
  ]) {
    testWidgets(
      'Stroop answers and feedback keep their positions at $size / $scale / $lang',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        tester.view.viewPadding = const FakeViewPadding(
          top: 24,
          left: 12,
          right: 8,
          bottom: 26,
        );
        tester.view.padding = tester.view.viewPadding;
        tester.platformDispatcher.localesTestValue = [Locale(lang)];
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            locale: Locale(lang),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: fiveMoreTheme(brightness: brightness),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
            home: ChallengeScreen(
              kind: ChallengeKind.stroop,
              difficulty: ChallengeDifficulty.extreme,
              onComplete: () {},
              onEmergencyExit: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();
        final card = find.byKey(const ValueKey('stroop-card'));
        final options = find.byType(FilledButton);
        final exit = find.text(appStrings.troubleWithTheChallenge);
        final exitBounds = tester.getRect(exit);
        expect(exit.hitTestable(), findsOneWidget);
        expect(exitBounds.bottom, lessThanOrEqualTo(size.height - 26));
        final scroll = tester
            .state<ScrollableState>(find.byType(Scrollable).first)
            .position;
        List<Rect> positions() => [
          for (final f in [card, ...List.generate(8, options.at)])
            tester.getRect(f).shift(Offset(0, scroll.pixels)),
        ];
        final layout = positions();
        for (var round = 0; round < 5; round++) {
          expect(positions(), layout);
          final description = tester
              .widget<Semantics>(
                find
                    .descendant(of: card, matching: find.byType(Semantics))
                    .first,
              )
              .properties
              .label;
          final (word, ink) = [
            for (final word in ChallengeInk.values)
              for (final ink in ChallengeInk.values)
                if (description ==
                    appStrings.theWordIsTheInkIsChoose(word.label, ink.label))
                  (word, ink),
          ].single;
          final wordPrompt = [
            appStrings.whatWordIsWritten,
            appStrings.readTheWord,
            appStrings.whichColorIsNamed,
            appStrings.matchTheText,
            appStrings.readTheLetters,
            appStrings.ignoreTheInk,
          ].any((prompt) => find.text(prompt).evaluate().isNotEmpty);
          final answer = wordPrompt ? word : ink;

          final colors = tester
              .widgetList<FilledButton>(options)
              .map((button) => button.style!.foregroundColor!.resolve({})!)
              .toSet();
          final byInk = find
              .text(appStrings.chooseByButtonInk)
              .evaluate()
              .isNotEmpty;
          expect(colors.length, byInk ? equals(8) : isIn([1, 4, 8]));
          final surface = tester.element(card).palette.panel.computeLuminance();
          for (final color in colors) {
            final lum = color.computeLuminance();
            final contrast = lum > surface
                ? (lum + .05) / (surface + .05)
                : (surface + .05) / (lum + .05);
            expect(contrast, greaterThanOrEqualTo(4.5));
          }
          final other = answer == word ? ink : word;
          final expected = (round == 2 ? other : answer).label;
          final match = byInk
              ? find.ancestor(
                  of: find.byWidgetPredicate(
                    (w) =>
                        w is Text &&
                        w.semanticsLabel ==
                            appStrings.theWordIsTheInkIsChoose(
                              w.data ?? '',
                              expected,
                            ),
                  ),
                  matching: options,
                )
              : find.widgetWithText(FilledButton, expected);
          final none = find.byKey(const ValueKey('stroop-none'));
          expect(none, findsOneWidget);
          final target = match.evaluate().isEmpty ? none : match;
          await tester.ensureVisible(target);
          await tester.pumpAndSettle();
          expect(target.hitTestable(), findsOneWidget);
          final offsetAtTap = scroll.pixels;
          await tester.tap(target);
          await tester.pump();
          expect(positions(), layout);
          expect(scroll.pixels, offsetAtTap);
          expect(tester.getRect(exit), exitBounds);
          await tester.pump(const Duration(milliseconds: 550));
          await tester.pumpAndSettle();
          final cue =
              find.text(appStrings.chooseByButtonInk).evaluate().isNotEmpty
              ? find.text(appStrings.chooseByButtonInk)
              : find.text(appStrings.chooseByButtonLabel);
          expect(tester.getTopLeft(cue).dy, greaterThanOrEqualTo(0));
          expect(
            tester.getTopLeft(cue).dy,
            lessThan(tester.getTopLeft(exit).dy),
          );
          expect(tester.takeException(), isNull);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
  testWidgets('correct-answer feedback keeps the task and exit in place', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: fiveMoreTheme(),
        home: ChallengeScreen(
          kind: ChallengeKind.math,
          difficulty: ChallengeDifficulty.easy,
          onComplete: () {},
          onEmergencyExit: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    final expression = find.byWidgetPredicate(
      (w) => w is Text && RegExp(r'^\d+ [ +−] \d+').hasMatch(w.data ?? ''),
    );
    final y = tester.getTopLeft(expression).dy;
    final answer = evaluateMath(tester.widget<Text>(expression).data!);
    await tester.tap(find.widgetWithText(FilledButton, '$answer'));
    await tester.pump();
    expect(tester.getTopLeft(expression).dy, y);
    await tester.pump(const Duration(milliseconds: 600));
    expect(tester.getTopLeft(expression).dy, y);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  test('saved mixed order and exact one-stage penalty survive restoration', () {
    final session = ChallengeSession(
      kind: ChallengeKind.mixed,
      difficulty: ChallengeDifficulty.hard,
      order: [ChallengeKind.math, ChallengeKind.memory, ChallengeKind.sequence],
    );
    session.submitCorrect();
    session.submitCorrect();
    final restored = ChallengeSession.restore(
      session.toJson(),
      session.kind,
      session.difficulty,
    )!;
    expect(restored.currentKind, ChallengeKind.sequence);
    restored.submitIncorrect();
    expect(restored.completedSteps, 1);
    expect(restored.currentKind, ChallengeKind.memory);
    expect(
      ChallengeSession.restore(
        session.toJson(),
        session.kind,
        ChallengeDifficulty.extreme,
      ),
      isNull,
    );
  });
  testWidgets(
    'reopening a ring continues saved stages and completes normally',
    (tester) async {
      final prefs = await SharedPreferences.getInstance();
      final progress = ChallengeSession(
        kind: ChallengeKind.math,
        difficulty: ChallengeDifficulty.easy,
      )..submitCorrect();
      await prefs.setString(
        'five_more.challenge.v1',
        jsonEncode({'identity': 'occurrence:0', 'session': progress.toJson()}),
      );
      var completed = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: fiveMoreTheme(),
          home: ChallengeScreen(
            kind: ChallengeKind.math,
            difficulty: ChallengeDifficulty.easy,
            progressIdentity: 'occurrence:0',
            onComplete: () => completed++,
            onEmergencyExit: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
      final expression = tester
          .widget<Text>(
            find.byWidgetPredicate(
              (w) =>
                  w is Text && RegExp(r'^\d+ [ +−] \d+').hasMatch(w.data ?? ''),
            ),
          )
          .data!;
      await tester.tap(
        find.widgetWithText(FilledButton, '${evaluateMath(expression)}'),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 1));
      expect(completed, 1);
      final checkpoint = jsonDecode(
        prefs.getString('five_more.challenge.v2.occurrence:0')!,
      ) as Map;
      expect(checkpoint['session']['completedSteps'], 2);
    },
  );
}
