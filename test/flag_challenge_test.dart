import 'dart:math';

import 'package:five_more/app/theme.dart';
import 'package:five_more/features/challenges/challenge_models.dart';
import 'package:five_more/features/challenges/challenge_screen.dart';
import 'package:five_more/features/challenges/flag_models.dart';
import 'package:five_more/features/challenges/flag_task.dart';
import 'package:five_more/l10n/strings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'each pool runs out before a flag repeats, including across saved mistakes',
    () {
      final random = Random(23);
      for (final level in ChallengeDifficulty.values) {
        final advanced = level.index >= ChallengeDifficulty.hard.index;
        final size = advanced ? 24 : 10;
        var session = ChallengeSession(
          kind: ChallengeKind.flags,
          difficulty: level,
        );
        expect(session.totalSteps, [3, 5, 7, 9][level.index]);
        CountryFlag? previous;
        for (var cycle = 0; cycle < 20; cycle++) {
          final asked = <CountryFlag>{};
          for (var i = 0; i < size; i++) {
            final q = session.flags.draw(random);
            expect(q.answer, isNot(previous));
            expect(asked.add(q.answer), isTrue);
            expect(q.choices.toSet(), hasLength(advanced ? 6 : 4));
            expect(q.choices.where((f) => f == q.answer), hasLength(1));
            if (i.isEven) {
              session.submitCorrect();
            } else {
              session.submitIncorrect();
            }
            final restored = ChallengeSession.restore(
              session.toJson(),
              session.kind,
              level,
            )!;
            expect(restored.flags.history, session.flags.history);
            session = restored;
            previous = q.answer;
          }
          expect(asked, countryFlags.take(size).toSet());
        }
      }
    },
  );

  test('legacy progress without flag history and malformed optional history stay usable', () {
    final session = ChallengeSession(
      kind: ChallengeKind.mixed,
      difficulty: ChallengeDifficulty.easy,
      order: [ChallengeKind.flags, ChallengeKind.math, ChallengeKind.flags],
    )..submitCorrect();
    for (final data in [
      session.toJson()..remove('seenFlags'),
      session.toJson()
        ..['seenFlags'] = ['unknown', 'france', 'france', null, 'mali'],
    ]) {
      final restored = ChallengeSession.restore(
        data,
        session.kind,
        session.difficulty,
      )!;
      expect(restored.currentKind, ChallengeKind.math);
      expect(restored.completedSteps, 1);
      expect(
        restored.flags.history,
        data.containsKey('seenFlags') ? ['france'] : isEmpty,
      );
      expect(restored.flags.draw(Random(1)).choices, hasLength(4));
    }
  });

  test('country names work across keyboards and recognized aliases without fuzzy matching', () {
    for (final language in ['en', 'ru']) {
      AppLanguage.instance.value = Locale(language);
      addTearDown(() => AppLanguage.instance.value = null);
      expect(countryFlags.map((f) => f.description).toSet(), hasLength(24));
      for (final flag in countryFlags) {
        expect(
          countryFlags.where((f) => f.accepts(flag.country.toUpperCase())),
          [flag],
        );
        expect(
          flag.description.toLowerCase(),
          isNot(contains(flag.country.toLowerCase())),
        );
      }
      for (final (name, id) in [
        (' Côte d’Ivoire ', FlagCountry.ivoryCoast),
        ('Берег Слоновой Кости', FlagCountry.ivoryCoast),
        ('кот-д ивуар', FlagCountry.ivoryCoast),
        ('Ivory Coast', FlagCountry.ivoryCoast),
        ('Голландия', FlagCountry.netherlands),
        ('The Netherlands', FlagCountry.netherlands),
        ('р.ф.', FlagCountry.russia),
        ('ФРГ', FlagCountry.germany),
        ('Austria', FlagCountry.austria),
        ('Австрия', FlagCountry.austria),
      ]) {
        expect(countryFlags.where((f) => f.accepts(name)).single.id, id);
      }
      for (final wrong in ['', '   ', 'Австралия', 'Мал', 'Guinea-Bissau']) {
        expect(countryFlags.any((f) => f.accepts(wrong)), isFalse);
      }
    }
  });

  Future<void> show(
    WidgetTester tester, {
    bool practice = true,
    ChallengeDifficulty level = ChallengeDifficulty.medium,
    String? identity,
    List<ChallengeKind> order = const [],
  }) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: fiveMoreTheme(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(1.5)),
          child: child!,
        ),
        home: ChallengeScreen(
          kind: order.isEmpty ? ChallengeKind.flags : ChallengeKind.mixed,
          order: order,
          difficulty: level,
          practice: practice,
          progressIdentity: identity,
          onComplete: () {},
          onEmergencyExit: practice ? null : () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  FlagQuestion question(WidgetTester tester) =>
      tester.widget<FlagTask>(find.byType(FlagTask)).question;

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pump();
  }

  testWidgets(
    'a practice mistake shows the flag, country and visual clue until continued',
    (tester) async {
      await show(tester);
      final first = question(tester);
      final image = tester.widget<Semantics>(
        find.byKey(const ValueKey('flag-image')),
      );
      expect(image.properties.label, first.answer.description);
      expect(find.text(first.answer.description), findsNothing);
      final wrong = first.choices.firstWhere((c) => c != first.answer);
      await tap(tester, find.text(wrong.country));
      await tester.pump(const Duration(seconds: 2));
      expect(find.text(first.answer.country), findsOneWidget);
      expect(find.text(first.answer.description), findsOneWidget);
      expect(find.byType(OutlinedButton), findsNothing);
      await tap(tester, find.text(appStrings.continuePractice));
      expect(question(tester).answer, isNot(first.answer));
      expect(find.text('1 / 5'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a live flag miss rolls back once and a resumed ring skips used flags',
    (tester) async {
      const identity = 'flag-ring:2';
      await show(tester, practice: false, identity: identity);
      final seen = <CountryFlag>{};
      for (var step = 0; step < 2; step++) {
        final q = question(tester);
        expect(seen.add(q.answer), isTrue);
        await tap(tester, find.text(q.answer.country));
        await tester.pump(const Duration(milliseconds: 550));
        await tester.pumpAndSettle();
      }
      expect(find.text('3 / 5'), findsOneWidget);
      final q = question(tester);
      expect(seen.add(q.answer), isTrue);
      await tap(
        tester,
        find.text(q.choices.firstWhere((c) => c != q.answer).country),
      );
      await tester.pumpAndSettle();
      expect(find.text('2 / 5'), findsOneWidget);
      expect(find.text(appStrings.continuePractice), findsNothing);
      expect(
        find.text(appStrings.troubleWithTheChallenge).hitTestable(),
        findsOneWidget,
      );
      expect(seen.add(question(tester).answer), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      await show(tester, practice: false, identity: identity);
      expect(find.text('2 / 5'), findsOneWidget);
      expect(seen, isNot(contains(question(tester).answer)));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('practice feedback in a mix goes back exactly one stage', (
    tester,
  ) async {
    await show(tester, order: [ChallengeKind.flags, ChallengeKind.sequence]);
    final first = question(tester);
    await tap(tester, find.text(first.answer.country));
    await tester.pump(const Duration(milliseconds: 510));
    expect(find.text('2 / 2'), findsOneWidget);
    await tap(tester, find.byKey(const ValueKey('sequence-number-3')));
    final second = question(tester);
    expect(second.answer, isNot(first.answer));
    expect(find.text('1 / 2'), findsOneWidget);
    await tap(
      tester,
      find.text(second.choices.firstWhere((c) => c != second.answer).country),
    );
    await tap(tester, find.text(appStrings.continuePractice));
    expect(question(tester).answer, isNot(isIn([first.answer, second.answer])));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'an empty answer keeps the extreme flag and a typed name advances once',
    (tester) async {
      await show(tester, practice: false, level: ChallengeDifficulty.extreme);
      final first = question(tester);
      await tester.enterText(find.byType(TextField), '   ');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(question(tester), first);
      await tester.enterText(find.byType(TextField), first.answer.country);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 550));
      await tester.pumpAndSettle();
      expect(find.text('2 / 9'), findsOneWidget);
      expect(question(tester).answer, isNot(first.answer));
      expect(
        find.text(appStrings.troubleWithTheChallenge).hitTestable(),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
