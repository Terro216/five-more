import 'dart:math';

import 'package:five_more/features/challenges/challenge_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('invisible typography never becomes part of a strict answer', () {
    const source = 'На рас\u00adсвете\u200b уже светло\ufe0f. Ёж проснулся!';
    const visible = 'На рассвете уже светло. Ёж проснулся!';
    expect(MirrorTextQuestion.clean(source), visible);
    final strict = const MirrorTextQuestion(source)
        .forDifficulty(ChallengeDifficulty.extreme);
    expect(strict.accepts(visible), isTrue);
    expect(strict.accepts(visible.replaceAll('Ё', 'Е')), isFalse);
    expect(strict.accepts(visible.replaceAll('!', '')), isFalse);
    expect(
      MirrorTextQuestion.clean('Это ссылка http\u00ads://example.test'),
      isNull,
    );
  });

  test(
    'extreme mirror checks punctuation, case, and ё for downloaded text too',
    () {
      final phrase = const MirrorTextQuestion('Ещё пять? Подъём — сейчас!')
          .forDifficulty(ChallengeDifficulty.extreme);
      expect(phrase.accepts('Ещё пять? Подъём - сейчас!'), isTrue);
      expect(phrase.accepts('Ещё пять? Подъём — сейчас'), isFalse);
      expect(phrase.accepts('Ещё пять? подъём — сейчас!'), isFalse);
      expect(phrase.accepts('Еще пять? Подъем — сейчас!'), isFalse);
    },
  );

  test(
    'mirror accepts complete readable phrases with normal typing variations',
    () {
      const question = MirrorTextQuestion('Я выбираю ранний подъём');
      expect(question.accepts('  я   ВЫБИРАЮ\nранний подъем  '), isTrue);
      expect(question.accepts(''), isFalse);
      expect(question.accepts('я выбираю ранний'), isFalse);
      expect(question.accepts('я выбираю ранний подьем'), isFalse);
      expect(
        question.accepts(question.text.split('').reversed.join()),
        isFalse,
      );
    },
  );

  test(
    'mirror difficulty increases phrase length and avoids consecutive repeats',
    () {
      for (var seed = 0; seed < 100; seed += 1) {
        final lengths = <int>[];
        for (final difficulty in ChallengeDifficulty.values) {
          final random = Random(seed);
          final first = generateMirrorTextQuestion(random, difficulty);
          final second = generateMirrorTextQuestion(
            random,
            difficulty,
            previous: first.text,
          );
          expect(second.text, isNot(first.text));
          if (difficulty == ChallengeDifficulty.extreme) {
            expect(first.accepts(first.text.toLowerCase()), isFalse);
            expect(
              first.accepts(first.text.substring(0, first.text.length - 1)),
              isFalse,
            );
          } else {
            expect(RegExp(r'^[а-яё ]+$').hasMatch(first.text), isTrue);
          }
          expect(first.accepts(first.text), isTrue);
          lengths.add(first.text.length);
        }
        expect(lengths[0], lessThan(lengths[1]));
        expect(lengths[1], lessThan(lengths[2]));
      }
    },
  );

  test(
    'captcha has clear mixed ASCII codes and bounded stable glyph rotations',
    () {
      for (final difficulty in ChallengeDifficulty.values) {
        for (var seed = 0; seed < 200; seed += 1) {
          final random = Random(seed);
          final question = generateCaptchaQuestion(random, difficulty);
          expect(question.code.length, [4, 5, 8, 10][difficulty.index]);
          expect(
            question.code
                .toUpperCase()
                .split('')
                .every(captchaAlphabet.contains),
            isTrue,
          );
          expect(RegExp('[A-Z]').hasMatch(question.code), isTrue);
          expect(RegExp('[0-9]').hasMatch(question.code), isTrue);
          expect(RegExp('[O0IL1B8S5Z2DQG]').hasMatch(question.code), isFalse);
          expect(question.rotations, hasLength(question.code.length));
          expect(
            question.rotations.every((value) => value.abs() <= .15),
            isTrue,
          );
          expect(() => question.rotations[0] = 1, throwsUnsupportedError);
          expect(
            question.accepts('  ${question.code.toLowerCase()}  '),
            difficulty != ChallengeDifficulty.extreme,
          );
          expect(question.accepts(question.code), isTrue);
          if (difficulty == ChallengeDifficulty.extreme) {
            expect(RegExp('[a-z]').hasMatch(question.code), isTrue);
            expect(question.accepts(question.code.toUpperCase()), isFalse);
          }
          expect(question.accepts(question.code.substring(1)), isFalse);
          expect(question.accepts('${question.code}A'), isFalse);
          expect(question.accepts(question.code.split('').join(' ')), isFalse);
          expect(
            generateCaptchaQuestion(
              random,
              difficulty,
              previous: question.code,
            ).code,
            isNot(question.code),
          );
        }
      }
    },
  );

  test('typed tasks have bounded rounds and mixed contains all seven screen tasks once', () {
    for (final difficulty in ChallengeDifficulty.values) {
      for (final kind in [ChallengeKind.mirror, ChallengeKind.captcha]) {
        final session = ChallengeSession(kind: kind, difficulty: difficulty);
        expect(
          session.totalSteps,
          difficulty.index >= 2 ? difficulty.index + 1 : 2,
        );
        expect(session.submitCorrect(), isFalse);
        session.submitIncorrect();
        expect(session.completedSteps, 0);
        while (!session.isComplete) {
          session.submitCorrect();
        }
        expect(session.submitCorrect(), isFalse);
      }
      final mixed = ChallengeSession(
        kind: ChallengeKind.mixed,
        difficulty: difficulty,
      );
      expect(
        mixed.rounds.toSet(),
        ChallengeKind.values
            .where(
              (kind) => ![
                ChallengeKind.mixed,
                ChallengeKind.qr,
                ChallengeKind.nfc,
                ChallengeKind.shake,
                ChallengeKind.maze,
              ].contains(kind),
            )
            .toSet(),
      );
      expect(mixed.rounds, hasLength(7));
    }
  });
}
