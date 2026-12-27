import 'dart:math';

import '../../l10n/strings.dart';
import '../../models/quote_credit.dart';
import 'flag_models.dart';

/// Wake-up tasks contain no network, storage, or alarm dependencies.
enum ChallengeKind {
  math,
  memory,
  stroop,
  sequence,
  mirror,
  captcha,
  qr,
  nfc,
  shake,
  maze,
  flags,
  mixed,
}

extension ChallengeKindLabel on ChallengeKind {
  String get label => switch (this) {
    ChallengeKind.math => appStrings.mathChallenge,
    ChallengeKind.memory => appStrings.memory,
    ChallengeKind.stroop => appStrings.colors,
    ChallengeKind.sequence => appStrings.numberOrder,
    ChallengeKind.mirror => appStrings.mirrorText,
    ChallengeKind.captcha => appStrings.pictureCode,
    ChallengeKind.qr => appStrings.qrCode,
    ChallengeKind.nfc => appStrings.nfcTag,
    ChallengeKind.shake => appStrings.shake,
    ChallengeKind.maze => appStrings.maze,
    ChallengeKind.flags => appStrings.flags,
    ChallengeKind.mixed => appStrings.mix,
  };

  String get description => switch (this) {
    ChallengeKind.math => appStrings.solveAFewSumsToWakeUp,
    ChallengeKind.memory => appStrings.rememberThePatternAndTapTheSame,
    ChallengeKind.stroop => appStrings.chooseTheInkColorIgnoringTheWord,
    ChallengeKind.sequence => appStrings.sequenceChallengeDescription,
    ChallengeKind.mirror => appStrings.mirrorChallengeDescription,
    ChallengeKind.captcha => appStrings.readAndEnterTheLettersAndNumbers,
    ChallengeKind.qr => appStrings.qrChallengeDescription,
    ChallengeKind.nfc => appStrings.nfcDescription,
    ChallengeKind.shake => appStrings.wakeUpYourPhoneWithASeries,
    ChallengeKind.maze => appStrings.tiltYourPhoneToGuideTheBall,
    ChallengeKind.flags => appStrings.identifyTheCountryByItsFlag,
    ChallengeKind.mixed => appStrings.shuffleTheChallengesOrChooseYourOwn,
  };
}

enum ChallengeDifficulty { easy, medium, hard, extreme }

extension ChallengeDifficultyLabel on ChallengeDifficulty {
  String get label => switch (this) {
    ChallengeDifficulty.easy => appStrings.relaxed,
    ChallengeDifficulty.medium => appStrings.medium,
    ChallengeDifficulty.hard => appStrings.hard,
    ChallengeDifficulty.extreme => appStrings.extreme,
  };

  String get description => switch (this) {
    ChallengeDifficulty.easy => appStrings.anEasyStart,
    ChallengeDifficulty.medium => appStrings.timeToWakeUp,
    ChallengeDifficulty.hard => appStrings.mentalMathAndFocusChallenges,
    ChallengeDifficulty.extreme => appStrings.moreStepsFewerHints,
  };
}

class MathQuestion {
  MathQuestion({
    required this.expression,
    required this.answer,
    required List<int> choices,
  }) : choices = List.unmodifiable(choices);

  final String expression;
  final int answer;
  final List<int> choices;

  bool accepts(int candidate) => candidate == answer;
}

MathQuestion generateMathQuestion(
  Random random,
  ChallengeDifficulty difficulty, {
  int round = 0,
}) {
  final int answer;
  final String expression;
  final boundedRound = round.clamp(0, 5);
  switch (difficulty) {
    case ChallengeDifficulty.easy:
      final a = 2 + random.nextInt(8 + boundedRound);
      final b = 2 + random.nextInt(8);
      if (random.nextBool()) {
        expression = '$a + $b';
        answer = a + b;
      } else {
        expression = '${a + b} − $a';
        answer = b;
      }
    case ChallengeDifficulty.medium:
      final a = 3 + random.nextInt(7);
      final b = 2 + random.nextInt(7);
      if (round.isEven) {
        expression = '$a × $b';
        answer = a * b;
      } else {
        final c = 5 + random.nextInt(16);
        expression = '${a + c} + $b';
        answer = a + c + b;
      }
    case ChallengeDifficulty.hard:
      final a = 12 + random.nextInt(19);
      final b = 7 + random.nextInt(9);
      final c = 2 + random.nextInt(12);
      if (random.nextBool()) {
        expression = '$a × $b − $c';
        answer = a * b - c;
      } else {
        expression = '$a × $b + $c';
        answer = a * b + c;
      }
    case ChallengeDifficulty.extreme:
      final a = 18 + random.nextInt(28);
      final b = 12 + random.nextInt(15);
      final c = 7 + random.nextInt(24);
      final d = 3 + random.nextInt(9);
      expression = '($a × $b) − ($c × $d)';
      answer = a * b - c * d;
  }

  final choices = <int>{answer};
  while (choices.length < 4) {
    final offset = 1 + random.nextInt(9);
    final candidate = answer + (random.nextBool() ? offset : -offset);
    choices.add(candidate);
  }
  return MathQuestion(
    expression: expression,
    answer: answer,
    choices: choices.toList()..shuffle(random),
  );
}

class MemoryPattern {
  MemoryPattern({
    required this.side,
    required Set<int> cells,
    required this.previewDuration,
  }) : cells = Set.unmodifiable(cells);

  final int side;
  final Set<int> cells;
  final Duration previewDuration;

  int get cellCount => side * side;

  bool accepts(Set<int> selected) =>
      selected.length == cells.length && cells.containsAll(selected);
}

MemoryPattern generateMemoryPattern(
  Random random,
  ChallengeDifficulty difficulty,
) {
  final side = [3, 4, 5, 6][difficulty.index];
  final cells = List.generate(side * side, (index) => index)..shuffle(random);
  final marked = switch (difficulty) {
    ChallengeDifficulty.easy => cells.take(3).toSet(),
    ChallengeDifficulty.medium => cells.take(5).toSet(),
    ChallengeDifficulty.hard => _memoryGroups(random, side, cells, const [
      4,
      4,
    ]),
    ChallengeDifficulty.extreme => _memoryGroups(random, side, cells, const [
      4,
      4,
      3,
    ]),
  };
  return MemoryPattern(
    side: side,
    cells: marked,
    previewDuration: Duration(
      milliseconds: [5000, 4000, 3000, 2000][difficulty.index],
    ),
  );
}

// Grow small shapes with a gap between them. Backtrack if the remaining
// space cannot fit the next shape. A group never wraps to the next row.
Set<int> _memoryGroups(
  Random random,
  int side,
  List<int> cells,
  List<int> sizes,
) {
  Iterable<int> neighbors(int cell) sync* {
    if (cell >= side) yield cell - side;
    if (cell < side * (side - 1)) yield cell + side;
    if (cell % side != 0) yield cell - 1;
    if (cell % side != side - 1) yield cell + 1;
  }

  final marked = <int>{};
  bool place(int group) {
    if (group == sizes.length) return true;
    final blocked = {...marked, ...marked.expand(neighbors)};
    for (final start in cells) {
      if (blocked.contains(start)) continue;
      final shape = {start};
      while (shape.length < sizes[group]) {
        final options = shape.expand(neighbors).toSet()
          ..removeAll(blocked)
          ..removeAll(shape);
        if (options.isEmpty) break;
        shape.add(options.elementAt(random.nextInt(options.length)));
      }
      if (shape.length != sizes[group]) continue;
      marked.addAll(shape);
      if (place(group + 1)) return true;
      marked.removeAll(shape);
    }
    return false;
  }

  if (!place(0)) throw StateError('Memory groups do not fit');
  return marked;
}

enum SequenceOrder { ascending, descending, oddThenEven }

/// An immutable permutation of 1..cellCount, displayed in [columns] columns.
class SequenceBoard {
  SequenceBoard._({
    required this.columns,
    required List<int> numbers,
    required this.order,
    required this.targets,
  }) : numbers = List.unmodifiable(numbers);

  final int columns;
  final List<int> numbers;
  final SequenceOrder order;
  final List<int> targets;

  int get cellCount => numbers.length;

  bool solved(int number, int completed) =>
      targets.take(completed).contains(number);

  SequenceBoard reshuffleRemaining(Random random, int completed) {
    final solvedNumbers = targets.take(completed).toSet();
    final original = numbers.where((n) => !solvedNumbers.contains(n)).toList();
    final remaining = [...original]..shuffle(random);
    if (remaining.length > 1 &&
        remaining.indexed.every((e) => e.$2 == original[e.$1])) {
      remaining.add(remaining.removeAt(0));
    }
    var next = 0;
    return SequenceBoard._(
      columns: columns,
      order: order,
      targets: targets,
      numbers: numbers
          .map((n) => solvedNumbers.contains(n) ? n : remaining[next++])
          .toList(),
    );
  }

  bool accepts(int candidate, {required int completedCount}) =>
      completedCount >= 0 &&
      completedCount < cellCount &&
      candidate == targets[completedCount];
}

SequenceBoard generateSequenceBoard(
  Random random,
  ChallengeDifficulty difficulty, {
  int round = 0,
}) {
  final count = switch (difficulty) {
    ChallengeDifficulty.easy => 6,
    ChallengeDifficulty.medium => 9,
    ChallengeDifficulty.hard => 16,
    ChallengeDifficulty.extreme => 25,
  };
  final order = difficulty == ChallengeDifficulty.extreme
      ? SequenceOrder.values[round % SequenceOrder.values.length]
      : SequenceOrder.ascending;
  final ascending = List.generate(count, (index) => index + 1);
  final targets = switch (order) {
    SequenceOrder.ascending => ascending,
    SequenceOrder.descending => ascending.reversed.toList(),
    SequenceOrder.oddThenEven => [
      ...ascending.where((n) => n.isOdd),
      ...ascending.where((n) => n.isEven),
    ],
  };
  final numbers = [...ascending]..shuffle(random);
  // Even an unlucky shuffle must leave a search task, not a sorted keypad.
  if (numbers.indexed.every((e) => e.$2 == targets[e.$1]) ||
      numbers.indexed.every((e) => e.$2 == e.$1 + 1)) {
    final first = numbers[0];
    numbers[0] = numbers[1];
    numbers[1] = first;
  }
  return SequenceBoard._(
    columns: difficulty.index >= 2 ? difficulty.index + 2 : 3,
    numbers: numbers,
    order: order,
    targets: List.unmodifiable(targets),
  );
}

enum ChallengeInk {
  red,
  blue,
  yellow,
  green,
  purple,
  skyBlue,
  orange,
  teal,
  pink,
}

enum StroopTarget { ink, word }

/// Only [byInk] scores the color of a button. Repeated colors always
/// require reading the button labels, keeping the correct answer unique.
enum StroopButtons { labels, pairs, monochrome, byInk }

List<StroopButtons> extremeStroopRounds(Random random) => [
  StroopButtons.labels,
  StroopButtons.monochrome,
  StroopButtons.pairs,
  StroopButtons.pairs,
  StroopButtons.byInk,
  StroopButtons.byInk,
]..shuffle(random);

typedef StroopChoice = ({ChallengeInk name, ChallengeInk ink});

extension ChallengeInkLabel on ChallengeInk {
  String get label => switch (this) {
    ChallengeInk.red => appStrings.red,
    ChallengeInk.blue => appStrings.blue,
    ChallengeInk.yellow => appStrings.yellow,
    ChallengeInk.green => appStrings.green,
    ChallengeInk.purple => appStrings.purple,
    ChallengeInk.skyBlue => appStrings.skyBlue,
    ChallengeInk.orange => appStrings.orange,
    ChallengeInk.teal => appStrings.teal,
    ChallengeInk.pink => appStrings.pink,
  };
}

class StroopQuestion {
  StroopQuestion({
    required this.word,
    required this.ink,
    required this.target,
    required this.buttons,
    required List<StroopChoice> choices,
  }) : choices = List.unmodifiable(choices);

  final ChallengeInk word;
  final ChallengeInk ink;
  final StroopTarget target;
  final StroopButtons buttons;
  final List<StroopChoice> choices;

  bool get byInk => buttons == StroopButtons.byInk;
  bool get acceptsNone => !choices.any(accepts);
  bool accepts(StroopChoice choice) =>
      (byInk ? choice.ink : choice.name) ==
      (target == StroopTarget.ink ? ink : word);
}

StroopQuestion generateStroopQuestion(
  Random random,
  ChallengeDifficulty difficulty, {
  StroopButtons? extremeButtons,
}) {
  final count = switch (difficulty) {
    ChallengeDifficulty.easy => 3,
    ChallengeDifficulty.medium => 4,
    ChallengeDifficulty.hard => 6,
    ChallengeDifficulty.extreme => 8,
  };
  final advanced = difficulty.index >= ChallengeDifficulty.hard.index;
  final colors =
      (advanced
              ? ChallengeInk.values
              : const [
                  ChallengeInk.red,
                  ChallengeInk.blue,
                  ChallengeInk.yellow,
                  ChallengeInk.green,
                  ChallengeInk.purple,
                ])
          .toList()
        ..shuffle(random);
  final choices = colors.take(count).toList();
  final ink = choices[0];
  final word = choices[1];
  final target = advanced && random.nextBool()
      ? StroopTarget.word
      : StroopTarget.ink;
  final buttons = difficulty == ChallengeDifficulty.extreme
      ? extremeButtons ?? extremeStroopRounds(random).first
      : StroopButtons.labels;
  final answer = target == StroopTarget.ink ? ink : word;
  // Replace only the scored attribute. Keep the same number of buttons
  // and a plausible distractor even when there is no correct option.
  final omit = random.nextInt(5) == 0;
  if (omit && buttons != StroopButtons.byInk) {
    choices[choices.indexOf(answer)] = colors[count];
  }
  choices.shuffle(random);
  final labelInks = switch (buttons) {
    StroopButtons.monochrome => List.filled(
      count,
      random.nextBool() ? word : ink,
    ),
    StroopButtons.pairs => [
      ...choices.take(4),
      ...choices.take(4),
    ]..shuffle(random),
    StroopButtons.labels || StroopButtons.byInk => choices.toList(),
  };
  if (advanced &&
      (buttons == StroopButtons.labels || buttons == StroopButtons.byInk)) {
    labelInks.shuffle(random);
    if (omit && buttons == StroopButtons.byInk) {
      labelInks[labelInks.indexOf(answer)] = colors[count];
    }
    if (!omit && difficulty == ChallengeDifficulty.extreme) {
      // Reading the correct name and following the correct color must
      // lead to two different buttons when the response rule can change.
      final index = choices.indexOf(answer);
      if (labelInks[index] == choices[index]) {
        final other = (index + 1 + random.nextInt(count - 1)) % count;
        labelInks[index] = labelInks[other];
        labelInks[other] = choices[index];
      }
    }
  }
  return StroopQuestion(
    word: word,
    ink: ink,
    target: target,
    buttons: buttons,
    choices: [
      for (var i = 0; i < count; i++) (name: choices[i], ink: labelInks[i]),
    ],
  );
}

/// The stored phrase is ordinary text; only its visual presentation is mirrored.
/// Tolerate typing conventions, not missing words or reversed answers.
class MirrorTextQuestion {
  const MirrorTextQuestion(this.text, {this.credit, this.strict = false});

  final String text;
  final QuoteCredit? credit;
  final bool strict;

  MirrorTextQuestion forDifficulty(ChallengeDifficulty difficulty) =>
      MirrorTextQuestion(
        text,
        credit: credit,
        strict: difficulty == ChallengeDifficulty.extreme,
      );

  bool accepts(String candidate) => strict
      ? _preciseKey(candidate) == _preciseKey(text)
      : answerKey(candidate) == answerKey(text);

  // Soft hyphens and variation selectors can arrive in HTML or cached
  // phrases. Never require a user to reproduce invisible typography.
  static final _invisible = RegExp(
    r'[\u00ad\u034f\u180b-\u180f\u200b-\u200f\u202a-\u202e\u2060-\u206f\ufe00-\ufe0f\ufeff]',
  );

  // Keyboard equivalents still require each punctuation mark, case and ё.
  static String _preciseKey(String value) => value
      .replaceAll(_invisible, '')
      .trim()
      .replaceAll(RegExp(r'[«»“”„]'), '"')
      .replaceAll(RegExp(r'[‘’]'), "'")
      .replaceAll(RegExp(r'[‐‑–—]'), '-')
      .replaceAll('…', '...');

  static String answerKey(String value) => value
      .toLowerCase()
      .replaceAll('ё', 'е')
      .replaceAll(RegExp(r'[\u0300-\u036f]'), '')
      .replaceAll(RegExp(r'[^а-яa-z0-9]+'), ' ')
      .trim();

  static String? clean(String? value, {bool english = false}) {
    if (value == null) return null;
    final phrase = value
        .replaceAll(_invisible, '')
        .replaceAll(RegExp(r'[\u0300-\u036f]'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (phrase.length < 12 ||
        phrase.length > 140 ||
        RegExp(
          r'[<>\x00-\x1f]|https?://|www\.',
          caseSensitive: false,
        ).hasMatch(phrase) ||
        !RegExp(
          english ? r'[a-z]' : r'[а-яё]',
          caseSensitive: false,
        ).hasMatch(phrase) ||
        (english && RegExp(r'[а-яё]', caseSensitive: false).hasMatch(phrase)) ||
        answerKey(phrase).split(' ').length < 2) {
      return null;
    }
    return phrase;
  }
}

MirrorTextQuestion generateMirrorTextQuestion(
  Random random,
  ChallengeDifficulty difficulty, {
  String? previous,
}) {
  final phrases = switch (difficulty) {
    ChallengeDifficulty.easy => [
      appStrings.mirrorEasyRise,
      appStrings.mirrorEasyMorning,
      appStrings.mirrorEasyDawn,
      appStrings.mirrorEasySleep,
    ],
    ChallengeDifficulty.medium => [
      appStrings.mirrorMediumEarly,
      appStrings.mirrorMediumMorning,
      appStrings.mirrorMediumStep,
      appStrings.mirrorMediumDaybreak,
    ],
    ChallengeDifficulty.extreme => [
      appStrings.mirrorExtremeBedtime,
      appStrings.mirrorExtremeMorning,
      appStrings.mirrorExtremeStep,
      appStrings.mirrorExtremeWindow,
    ],
    ChallengeDifficulty.hard => [
      appStrings.mirrorHardAlarm,
      appStrings.mirrorHardMorning,
      appStrings.mirrorHardEyes,
      appStrings.mirrorHardDay,
    ],
  };
  final choices = phrases.where((phrase) => phrase != previous).toList();
  return MirrorTextQuestion(choices[random.nextInt(choices.length)])
      .forDifficulty(difficulty);
}

/// Excludes easily confused pairs such as O/0, I/l/1, B/8 and S/5.
const captchaLetters = 'ACEFHJKMNPRTUVWXY';
const captchaDigits = '34679';
const captchaAlphabet = '$captchaLetters$captchaDigits';

class CaptchaQuestion {
  CaptchaQuestion({
    required this.code,
    required List<double> rotations,
    required this.decorationSeed,
    this.caseSensitive = false,
  }) : rotations = List.unmodifiable(rotations);

  final String code;
  final List<double> rotations;
  final int decorationSeed;

  final bool caseSensitive;
  bool accepts(String candidate) =>
      (caseSensitive ? candidate.trim() : candidate.trim().toUpperCase()) ==
      code;
}

CaptchaQuestion generateCaptchaQuestion(
  Random random,
  ChallengeDifficulty difficulty, {
  String? previous,
}) {
  final length = [4, 5, 8, 10][difficulty.index];
  final strict = difficulty == ChallengeDifficulty.extreme;
  String pick(String alphabet) => alphabet[random.nextInt(alphabet.length)];
  String code;
  do {
    final characters = [
      pick(captchaLetters),
      pick(captchaDigits),
      if (strict) ...[
        // Use lower-case shapes distinguishable from their capitals even
        // on small screens. In particular, never rely on size alone.
        for (var i = 0; i < 4; i++) pick('aefhnrt'),
        for (var i = 0; i < 3; i++) pick(captchaLetters),
        pick(captchaDigits),
      ] else
        for (var index = 2; index < length; index++) pick(captchaAlphabet),
    ]..shuffle(random);
    code = characters.join();
  } while (code == previous);
  return CaptchaQuestion(
    code: code,
    caseSensitive: strict,
    rotations: List.generate(length, (_) => (random.nextDouble() - .5) * .3),
    decorationSeed: random.nextInt(1 << 30),
  );
}

/// A mistake retries the preceding stage, bounded at the first stage.
class ChallengeSession {
  ChallengeSession({
    required this.kind,
    required this.difficulty,
    Random? random,
    List<ChallengeKind> order = const [],
  }) : rounds = _buildRounds(kind, difficulty, random ?? Random(), order);

  ChallengeSession._restored(
    this.kind,
    this.difficulty,
    this.rounds,
    this._completedSteps,
    this._mistakes,
  );

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'difficulty': difficulty.name,
    'rounds': rounds.map((r) => r.name).toList(),
    'completedSteps': completedSteps,
    'mistakes': mistakes,
    if (rounds.contains(ChallengeKind.flags)) 'seenFlags': flags.history,
  };

  static ChallengeSession? restore(
    Map<String, dynamic> data,
    ChallengeKind kind,
    ChallengeDifficulty difficulty,
  ) {
    if (data['kind'] != kind.name || data['difficulty'] != difficulty.name) {
      return null;
    }
    final raw = data['rounds'];
    final completed = data['completedSteps'], mistakes = data['mistakes'];
    if (raw is! List ||
        raw.isEmpty ||
        raw.length > 12 ||
        completed is! int ||
        completed < 0 ||
        completed > raw.length ||
        mistakes is! int ||
        mistakes < 0) {
      return null;
    }
    final rounds = <ChallengeKind>[];
    for (final value in raw) {
      final round = ChallengeKind.values
          .where((r) => r.name == value && r != ChallengeKind.mixed)
          .firstOrNull;
      if (round == null || (kind != ChallengeKind.mixed && round != kind)) {
        return null;
      }
      rounds.add(round);
    }
    return ChallengeSession._restored(
      kind,
      difficulty,
      List.unmodifiable(rounds),
      completed,
      mistakes,
    )..flags.restore(data['seenFlags']);
  }

  final ChallengeKind kind;
  final ChallengeDifficulty difficulty;
  final List<ChallengeKind> rounds;
  late final flags = FlagDeck(
    advanced: difficulty.index >= ChallengeDifficulty.hard.index,
  );
  int _completedSteps = 0;
  int _mistakes = 0;

  int get completedSteps => _completedSteps;
  int get mistakes => _mistakes;
  int get totalSteps => rounds.length;
  bool get isComplete => _completedSteps >= totalSteps;
  double get progress => _completedSteps / totalSteps;
  ChallengeKind get currentKind =>
      rounds[_completedSteps.clamp(0, totalSteps - 1)];

  void submitIncorrect() {
    if (!isComplete) {
      _mistakes += 1;
      _completedSteps = max(0, _completedSteps - 1);
    }
  }

  /// Returns true only when this answer completes the session.
  bool submitCorrect() {
    if (isComplete) return false;
    _completedSteps += 1;
    return isComplete;
  }

  static List<ChallengeKind> _buildRounds(
    ChallengeKind kind,
    ChallengeDifficulty difficulty,
    Random random,
    List<ChallengeKind> order,
  ) {
    if (kind == ChallengeKind.mixed) {
      final configured = order
          .where((k) => k != ChallengeKind.mixed)
          .take(12)
          .toList();
      if (configured.isNotEmpty) return List.unmodifiable(configured);
      final rounds = [
        ChallengeKind.math,
        ChallengeKind.memory,
        ChallengeKind.stroop,
        ChallengeKind.sequence,
        ChallengeKind.mirror,
        ChallengeKind.captcha,
        ChallengeKind.flags,
      ]..shuffle(random);
      return List.unmodifiable(rounds);
    }
    final count = switch (kind) {
      ChallengeKind.math => difficulty.index + 2,
      ChallengeKind.memory => difficulty.index >= 2 ? difficulty.index + 1 : 2,
      ChallengeKind.stroop => difficulty.index + 3,
      ChallengeKind.sequence => difficulty.index >= 2 ? 3 : 2,
      ChallengeKind.mirror => difficulty.index >= 2 ? difficulty.index + 1 : 2,
      ChallengeKind.captcha => difficulty.index >= 2 ? difficulty.index + 1 : 2,
      ChallengeKind.nfc ||
      ChallengeKind.qr ||
      ChallengeKind.shake ||
      ChallengeKind.maze => 1,
      ChallengeKind.flags => 3 + difficulty.index * 2,
      ChallengeKind.mixed => throw StateError('Mixed rounds are handled above'),
    };
    return List.unmodifiable(List.filled(count, kind));
  }
}
