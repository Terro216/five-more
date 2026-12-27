import 'ui_helpers.dart';

import 'package:five_more/app/theme.dart';
import 'package:five_more/features/challenges/challenge_models.dart';
import 'package:five_more/features/challenges/challenge_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<ValueNotifier<bool>> showChallenge(
    WidgetTester tester, {
    ChallengeKind kind = ChallengeKind.memory,
    ChallengeDifficulty difficulty = ChallengeDifficulty.easy,
    bool accessibleNavigation = false,
    double width = 390,
    double height = 844,
    double textScale = 1,
    VoidCallback? onComplete,
    VoidCallback? onEmergencyExit,
  }) async {
    tester.view.physicalSize = Size(width, height);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final navigation = ValueNotifier(accessibleNavigation);
    addTearDown(navigation.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: fiveMoreTheme(),
        locale: const Locale('ru'),
        supportedLocales: const [Locale('ru'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        builder: (context, child) => ValueListenableBuilder<bool>(
          valueListenable: navigation,
          builder: (context, accessible, _) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              accessibleNavigation: accessible,
              textScaler: TextScaler.linear(textScale),
            ),
            child: child!,
          ),
        ),
        home: ChallengeScreen(
          kind: kind,
          difficulty: difficulty,
          practice: onEmergencyExit == null,
          onComplete: onComplete ?? () {},
          onEmergencyExit: onEmergencyExit,
        ),
      ),
    );
    return navigation;
  }

  Future<void> tapVisible(WidgetTester tester, Finder control) async {
    await tester.ensureVisible(control);
    await tester.pumpAndSettle();
    await tester.tap(control);
    await tester.pump();
  }

  testWidgets('ordinary memory preview still ends after five seconds', (
    tester,
  ) async {
    await showChallenge(tester);
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('Запомни рисунок'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Повтори рисунок'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('background time does not consume or refill a memory preview', (
    tester,
  ) async {
    await showChallenge(tester, difficulty: ChallengeDifficulty.extreme);
    await tester.pump(const Duration(milliseconds: 1250));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(const Duration(seconds: 30));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 749));
    expect(find.text('Запомни рисунок'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.text('Повтори рисунок'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final practice in [true, false]) {
    testWidgets(
      'memory waits behind the ${practice ? 'difficulty menu' : 'emergency dialog'}',
      (tester) async {
        await showChallenge(
          tester,
          difficulty: ChallengeDifficulty.extreme,
          onEmergencyExit: practice
              ? null
              : () => fail('The dialog was cancelled'),
        );
        final circles = find.descendant(
          of: find.byKey(const ValueKey('complete-memory-preview')),
          matching: find.byIcon(Icons.circle),
        );
        expect(circles, findsNWidgets(11));
        await tester.tap(
          practice
              ? find.byKey(const ValueKey('practice-difficulty'))
              : find.text('Проблема с заданием'),
        );
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 5));
        expect(circles, findsNothing);
        if (practice) {
          await tester.tapAt(const Offset(380, 820));
        } else {
          await tester.tap(find.text('Вернуться к заданию'));
        }
        await tester.pumpAndSettle();
        expect(circles, findsNWidgets(11));
        expect(find.text('Запомни рисунок'), findsOneWidget);
        await tester.pump(const Duration(seconds: 2));
        expect(find.text('Повтори рисунок'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('accessible memory previews wait for the manual action', (
    tester,
  ) async {
    await showChallenge(tester, accessibleNavigation: true);
    await tester.pump(const Duration(seconds: 30));
    expect(find.text('Запомни рисунок'), findsOneWidget);
    await tapVisible(tester, find.text('Запомнил, начнём'));
    expect(find.text('Повтори рисунок'), findsOneWidget);
    await tapVisible(tester, find.text('Посмотреть ещё раз'));
    await tester.pump(const Duration(seconds: 30));
    expect(find.text('Запомни рисунок'), findsOneWidget);
    await tapVisible(tester, find.text('Запомнил, начнём'));
    expect(find.text('Повтори рисунок'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('accessibility changes cancel and restart a pending preview', (
    tester,
  ) async {
    final navigation = await showChallenge(tester);
    await tester.pump(const Duration(seconds: 2));
    navigation.value = true;
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(find.text('Запомни рисунок'), findsOneWidget);
    navigation.value = false;
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('Запомни рисунок'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Повтори рисунок'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final difficulty in [
    ChallengeDifficulty.hard,
    ChallengeDifficulty.extreme,
  ]) {
    testWidgets(
      '${difficulty.name} memory reveals the entire pattern before starting the timer',
      (tester) async {
        await showChallenge(
          tester,
          difficulty: difficulty,
          width: 320,
          height: 640,
          textScale: 1.5,
          onEmergencyExit: () {},
        );
        final preview = find.byKey(const ValueKey('complete-memory-preview'));
        final bounds = tester.getRect(preview);
        expect(bounds.left, greaterThanOrEqualTo(0));
        expect(bounds.right, lessThanOrEqualTo(320));
        expect(bounds.top, greaterThanOrEqualTo(0));
        expect(
          bounds.bottom,
          lessThanOrEqualTo(
            tester.getRect(find.text('Проблема с заданием')).top,
          ),
        );
        final cells = find.descendant(
          of: preview,
          matching: find.byType(DecoratedBox),
        );
        expect(
          cells,
          findsNWidgets(difficulty == ChallengeDifficulty.hard ? 25 : 36),
        );
        for (final element in cells.evaluate()) {
          final cell = tester.getRect(find.byWidget(element.widget));
          expect(bounds.contains(cell.center), isTrue);
        }
        await tester.pump(
          Duration(
            milliseconds: difficulty == ChallengeDifficulty.hard ? 2999 : 1999,
          ),
        );
        expect(preview, findsOneWidget);
        await tester.pump(const Duration(milliseconds: 1));
        expect(preview, findsNothing);
        expect(find.text('Повтори рисунок'), findsOneWidget);
        final board = tester.getRect(
          find.byKey(const ValueKey('memory-board')),
        );
        expect(board, bounds);
        for (
          var i = 0;
          i < (difficulty == ChallengeDifficulty.hard ? 25 : 36);
          i++
        ) {
          final cell = find.byKey(ValueKey('memory-cell-$i'));
          expect(tester.getSize(cell).shortestSide, greaterThanOrEqualTo(48));
          expect(cell.hitTestable(), findsOneWidget);
        }
        expect(find.text('Посмотреть ещё раз'), findsNothing);
        expect(find.text('Проблема с заданием').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  for (final kind in [ChallengeKind.memory, ChallengeKind.sequence]) {
    testWidgets(
      'wide ${kind.name} keeps the whole grid and emergency on screen',
      (tester) async {
        tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 22);
        tester.view.padding = tester.view.viewPadding;
        addTearDown(tester.view.reset);
        await showChallenge(
          tester,
          kind: kind,
          difficulty: ChallengeDifficulty.extreme,
          width: 740,
          height: 360,
          textScale: 1.5,
          onEmergencyExit: () {},
        );
        final memory = kind == ChallengeKind.memory;
        if (memory) {
          final preview = tester.getRect(
            find.byKey(const ValueKey('complete-memory-preview')),
          );
          await tester.pump(const Duration(milliseconds: 2000));
          expect(
            tester.getRect(find.byKey(const ValueKey('memory-board'))),
            preview,
          );
        }
        for (var i = 0; i < (memory ? 36 : 25); i++) {
          final cell = find.byKey(
            ValueKey(memory ? 'memory-cell-$i' : 'sequence-number-${i + 1}'),
          );
          expect(tester.getSize(cell).shortestSide, greaterThanOrEqualTo(48));
          expect(cell.hitTestable(), findsOneWidget);
        }
        expect(find.text('Проблема с заданием').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'empty and unfinished signed math input keep the current question',
    (tester) async {
      await showChallenge(
        tester,
        kind: ChallengeKind.math,
        difficulty: ChallengeDifficulty.extreme,
        onEmergencyExit: () {},
      );
      final expression = find.byWidgetPredicate(
        (w) => w is Text && RegExp(r'^\(\d+ × ').hasMatch(w.data ?? ''),
      );
      final input = find.byKey(const ValueKey('math-answer-input'));
      await tester.enterText(
        input,
        '${evaluateMath(tester.widget<Text>(expression).data!)}',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump(const Duration(milliseconds: 550));
      final second = tester.widget<Text>(expression).data;
      for (final value in ['', '-']) {
        await tester.enterText(input, value);
        await tester.pump();
        expect(
          tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
          isNull,
        );
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect(find.text('2 / 5'), findsOneWidget);
        expect(tester.widget<Text>(expression).data, second);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final difficulty in ChallengeDifficulty.values) {
    testWidgets(
      '${difficulty.name} math fits doubled text and keeps emergency reachable',
      (tester) async {
        var completions = 0;
        var exits = 0;
        await showChallenge(
          tester,
          kind: ChallengeKind.math,
          difficulty: difficulty,
          width: 320,
          height: 640,
          textScale: 2,
          onComplete: () => completions += 1,
          onEmergencyExit: () => exits += 1,
        );
        final emergency = find.text('Проблема с заданием');
        for (var step = 0; step < difficulty.index + 2; step += 1) {
          final expressionFinder = find.byWidgetPredicate(
            (widget) =>
                widget is Text &&
                RegExp(r'^\(?\d+ [ +−×÷] \d+').hasMatch(widget.data ?? ''),
          );
          final expression = tester.widget<Text>(expressionFinder).data!;
          await tester.ensureVisible(expressionFinder);
          await tester.pumpAndSettle();
          expect(expressionFinder.hitTestable(), findsOneWidget);
          if (difficulty.index >= 2) {
            final input = find.byKey(const ValueKey('math-answer-input'));
            await tester.ensureVisible(input);
            await tester.enterText(input, '${evaluateMath(expression)}');
            await tester.testTextInput.receiveAction(TextInputAction.done);
            await tester.pump(const Duration(milliseconds: 500));
            expect(emergency.hitTestable(), findsOneWidget);
            continue;
          }
          final answers = find.byType(FilledButton);
          expect(answers, findsNWidgets(4));
          for (var index = 0; index < 4; index += 1) {
            final answer = answers.at(index);
            await tester.ensureVisible(answer);
            await tester.pumpAndSettle();
            expect(answer.hitTestable(), findsOneWidget);
            final size = tester.getSize(answer);
            expect(size.width, greaterThanOrEqualTo(48));
            expect(size.height, greaterThanOrEqualTo(48));
            final paragraph = tester.renderObject<RenderParagraph>(
              find.descendant(of: answer, matching: find.byType(RichText)),
            );
            expect(
              paragraph.getMaxIntrinsicHeight(paragraph.size.width),
              lessThanOrEqualTo(paragraph.size.height + 0.01),
              reason: 'The complete answer must fit without vertical clipping.',
            );
            expect(emergency.hitTestable(), findsOneWidget);
          }
          expect(tester.takeException(), isNull);
          final correct = find.widgetWithText(
            FilledButton,
            '${_calculateExpression(expression)}',
          );
          await tapVisible(tester, correct);
          await tester.pump(const Duration(milliseconds: 500));
        }
        expect(completions, 1);
        expect(exits, 0);
        expect(emergency.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}

int _calculateExpression(String expression) => evaluateMath(expression);
