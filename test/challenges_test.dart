import 'ui_helpers.dart';

import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:five_more/features/challenges/challenge_models.dart';
import 'package:five_more/features/challenges/challenge_screen.dart';

void main() {
  group('Math questions', () {
    test('each generated question has exactly one correct choice', () {
      for (final difficulty in ChallengeDifficulty.values) {
        for (var seed = 0; seed < 200; seed += 1) {
          final question = generateMathQuestion(
            Random(seed),
            difficulty,
            round: seed % 5,
          );
          expect(question.choices, hasLength(4));
          expect(question.choices.toSet(), hasLength(4));
          expect(question.choices.where(question.accepts), [question.answer]);
          expect(question.answer, _calculateExpression(question.expression));
        }
      }
    });
  });

  group('Memory patterns', () {
    test('patterns contain unique, valid cells and reject partial guesses', () {
      for (final difficulty in ChallengeDifficulty.values) {
        for (var seed = 0; seed < 100; seed += 1) {
          final pattern = generateMemoryPattern(Random(seed), difficulty);
          expect(pattern.cells, hasLength([3, 5, 8, 11][difficulty.index]));
          expect(
            pattern.previewDuration.inMilliseconds,
            [5000, 4000, 3000, 2500][difficulty.index],
          );
          expect(pattern.cells.length, lessThan(pattern.cellCount));
          expect(
            pattern.cells.every(
              (cell) => cell >= 0 && cell < pattern.cellCount,
            ),
            isTrue,
          );
          expect(pattern.accepts({...pattern.cells}), isTrue);
          expect(pattern.accepts({}), isFalse);
          final incomplete = {...pattern.cells}..remove(pattern.cells.first);
          expect(pattern.accepts(incomplete), isFalse);
          final extra = List.generate(
            pattern.cellCount,
            (i) => i,
          ).firstWhere((cell) => !pattern.cells.contains(cell));
          expect(pattern.accepts({...pattern.cells, extra}), isFalse);
        }
      }
    });

    test('advanced patterns form separate groups without row wrapping', () {
      for (final level in [
        ChallengeDifficulty.hard,
        ChallengeDifficulty.extreme,
      ]) {
        final patterns = <String>{};
        for (var seed = 0; seed < 500; seed++) {
          final pattern = generateMemoryPattern(Random(seed), level);
          patterns.add((pattern.cells.toList()..sort()).join(','));
          final left = {...pattern.cells};
          final groups = <int>[];
          final side = pattern.side;
          while (left.isNotEmpty) {
            final group = [left.first];
            left.remove(group.first);
            for (var i = 0; i < group.length; i++) {
              final current = group[i];
              final adjacent = left
                  .where(
                    (n) =>
                        (current ~/ side - n ~/ side).abs() +
                            (current % side - n % side).abs() ==
                        1,
                  )
                  .toList();
              group.addAll(adjacent);
              left.removeAll(adjacent);
            }
            groups.add(group.length);
          }
          expect(
            groups..sort(),
            level == ChallengeDifficulty.hard ? [4, 4] : [3, 4, 4],
          );
        }
        expect(patterns.length, greaterThan(450));
      }
    });
  });

  group('Stroop questions', () {
    test('advanced rounds independently draw targets and colored options', () {
      for (final difficulty in ChallengeDifficulty.values) {
        final advanced = difficulty.index >= ChallengeDifficulty.hard.index;
        final random = Random(42);
        final pairs = <(StroopTarget, StroopTarget)>{};
        var differentInk = false;
        StroopTarget? previous;
        for (var round = 0; round < 200; round++) {
          final question = generateStroopQuestion(random, difficulty);
          final names = question.choices.map((choice) => choice.name).toList();
          final inks = question.choices.map((choice) => choice.ink).toSet();
          expect(names.toSet().length, [3, 4, 6, 8][difficulty.index]);
          expect(names.length, names.toSet().length);
          if (difficulty != ChallengeDifficulty.extreme) {
            expect(names.toSet(), inks);
            expect(question.buttons, StroopButtons.labels);
          }
          expect(question.ink, isNot(question.word));
          final answer = question.choices.where(question.accepts).single;
          expect(
            question.byInk ? answer.ink : answer.name,
            question.target == StroopTarget.ink ? question.ink : question.word,
          );
          differentInk |= question.choices.any(
            (choice) => choice.name != choice.ink,
          );
          if (previous != null) pairs.add((previous, question.target));
          previous = question.target;
        }
        final targets = advanced ? StroopTarget.values : [StroopTarget.ink];
        expect(pairs, {
          for (final a in targets)
            for (final b in targets) (a, b),
        });
        expect(differentInk, advanced);
      }
    });

    test(
      'extreme has one valid button even for repeated and conflicting inks',
      () {
        final random = Random(87);
        for (var run = 0; run < 500; run++) {
          final rounds = extremeStroopRounds(random);
          expect(
            rounds.length,
            ChallengeSession(
              kind: ChallengeKind.stroop,
              difficulty: ChallengeDifficulty.extreme,
            ).totalSteps,
          );
          expect(
            rounds.where((b) => b == StroopButtons.monochrome),
            hasLength(1),
          );
          expect(rounds.where((b) => b == StroopButtons.byInk), hasLength(2));
          expect(rounds.where((b) => b == StroopButtons.pairs), hasLength(2));
          for (final buttons in rounds) {
            final q = generateStroopQuestion(
              random,
              ChallengeDifficulty.extreme,
              extremeButtons: buttons,
            );
            final inks = q.choices.map((c) => c.ink);
            final copies = buttons == StroopButtons.monochrome
                ? 8
                : buttons == StroopButtons.pairs
                ? 2
                : 1;
            for (final ink in inks.toSet()) {
              expect(inks.where((c) => c == ink), hasLength(copies));
            }
            final correct = q.choices.where(q.accepts).single;
            final target = q.target == StroopTarget.ink ? q.ink : q.word;
            expect(q.byInk ? correct.ink : correct.name, target);
            if (copies == 1) expect(correct.ink, isNot(correct.name));
          }
        }
      },
    );
  });

  group('Challenge progression', () {
    test('mistakes return one step and never prevent completion', () {
      final session = ChallengeSession(
        kind: ChallengeKind.math,
        difficulty: ChallengeDifficulty.medium,
      );
      expect(session.submitCorrect(), isFalse);
      for (var attempt = 0; attempt < 100; attempt += 1) {
        session.submitIncorrect();
      }
      expect(session.completedSteps, 0);
      expect(session.mistakes, 100);
      while (!session.isComplete) {
        session.submitCorrect();
      }
      expect(session.progress, 1);
      expect(session.submitCorrect(), isFalse);
      session.submitIncorrect();
      expect(session.mistakes, 100);
    });

    test('mixed mode includes every concrete task exactly once', () {
      final session = ChallengeSession(
        kind: ChallengeKind.mixed,
        difficulty: ChallengeDifficulty.hard,
        random: Random(12),
      );
      expect(session.rounds.toSet(), {
        ChallengeKind.math,
        ChallengeKind.memory,
        ChallengeKind.stroop,
        ChallengeKind.sequence,
        ChallengeKind.mirror,
        ChallengeKind.captcha,
        ChallengeKind.flags,
      });
      expect(session.rounds, hasLength(7));
    });
  });

  testWidgets('practice math renders answers without stopping a live alarm', (
    tester,
  ) async {
    var completed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: ChallengeScreen(
          kind: ChallengeKind.math,
          difficulty: ChallengeDifficulty.easy,
          practice: true,
          onComplete: () => completed = true,
        ),
      ),
    );
    expect(find.text('Пробный подъём'), findsOneWidget);
    expect(find.byType(FilledButton), findsNWidgets(4));
    expect(find.text('Проблема с заданием'), findsNothing);
    expect(completed, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('emergency exit needs confirmation', (tester) async {
    var exited = false;
    await tester.pumpWidget(
      MaterialApp(
        home: ChallengeScreen(
          kind: ChallengeKind.math,
          difficulty: ChallengeDifficulty.easy,
          onComplete: () {},
          onEmergencyExit: () => exited = true,
        ),
      ),
    );
    await tester.tap(find.text('Проблема с заданием'));
    await tester.pumpAndSettle();
    expect(exited, isFalse);
    expect(find.text('Аварийная остановка'), findsOneWidget);
    await completeEmergencyHold(tester);
    await tester.pumpAndSettle();
    expect(exited, isTrue);
  });

  testWidgets('solving all steps completes exactly once', (tester) async {
    var completions = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: ChallengeScreen(
          kind: ChallengeKind.math,
          difficulty: ChallengeDifficulty.easy,
          practice: true,
          onComplete: () => completions += 1,
        ),
      ),
    );
    for (var step = 0; step < 2; step += 1) {
      final expression = tester.widget<Text>(
        find.byWidgetPredicate(
          (widget) =>
              widget is Text &&
              RegExp(r'^\d+ [ +−×÷] \d+').hasMatch(widget.data ?? ''),
        ),
      );
      final answer = _calculateExpression(expression.data!);
      final choice = find.widgetWithText(FilledButton, '$answer');
      await tester.ensureVisible(choice);
      await tester.tap(choice);
      await tester.pump(const Duration(milliseconds: 500));
    }
    expect(completions, 1);
    await tester.pump(const Duration(seconds: 2));
    expect(completions, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('memory preview can be dismissed without waiting', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ChallengeScreen(
          kind: ChallengeKind.memory,
          difficulty: ChallengeDifficulty.hard,
          practice: true,
          onComplete: () {},
        ),
      ),
    );
    expect(find.text('Запомни рисунок'), findsOneWidget);
    await tester.ensureVisible(find.text('Запомнил, начнём'));
    await tester.tap(find.text('Запомнил, начнём'));
    await tester.pump();
    expect(find.text('Повтори рисунок'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

int _calculateExpression(String expression) => evaluateMath(expression);
