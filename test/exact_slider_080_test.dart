import 'package:five_more/features/alarms/alarm_editor.dart';
import 'package:five_more/widgets/exact_slider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'first hour uses two thirds of the budget and typing stays exact',
    (tester) async {
      var saved = 15;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, update) => ExactSlider(
                label: 'Переносы',
                unit: 'мин',
                min: 0,
                max: 300,
                value: saved,
                steps: snoozeBudgetSteps,
                onChanged: (v) => update(() => saved = v),
              ),
            ),
          ),
        ),
      );
      Slider slider() => tester.widget<Slider>(find.byType(Slider));
      for (final (pos, expected) in [
        (0, 0),
        (1, 1),
        (59, 59),
        (60, 60),
        (61, 65),
        (72, 120),
        (73, 130),
        (90, 300),
      ]) {
        slider().onChanged!(pos.toDouble());
        await tester.pump();
        expect(saved, expected);
        expect(slider().value, pos);
      }
      expect(slider().max, 90);
      await tester.enterText(find.byType(TextField), '127');
      await tester.pump();
      expect(saved, 127);
      expect(slider().semanticFormatterCallback!(slider().value), '127 мин');
    },
  );

  testWidgets(
    'invalid exact edits remain visible and nap can exceed slider range',
    (tester) async {
      var saved = 20;
      var valid = true;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => ExactSlider(
                label: 'Вздремнуть',
                unit: 'мин',
                value: saved,
                min: 1,
                max: 1440,
                sliderMax: 180,
                onValidityChanged: (v) => valid = v,
                onChanged: (v) => setState(() => saved = v),
              ),
            ),
          ),
        ),
      );
      for (final text in ['', '1.5', '-1', '1441']) {
        await tester.enterText(find.byType(TextField), text);
        await tester.pump();
        expect(valid, isFalse);
        expect(saved, 20);
        expect(
          tester.widget<TextField>(find.byType(TextField)).controller!.text,
          text,
        );
        expect(find.text('Целое число от 1 до 1440'), findsOneWidget);
      }
      await tester.enterText(find.byType(TextField), '1440');
      await tester.pump();
      expect(valid, isTrue);
      expect(saved, 1440);
      expect(tester.widget<Slider>(find.byType(Slider)).value, 180);
      tester.widget<Slider>(find.byType(Slider)).onChanged!(1);
      await tester.pump();
      expect(saved, 1);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '1',
      );
    },
  );
}
