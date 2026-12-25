import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../../l10n/strings.dart';
import 'challenge_models.dart';
import 'flag_models.dart';

class FlagTask extends StatefulWidget {
  const FlagTask({
    super.key,
    required this.question,
    required this.progress,
    required this.difficulty,
    required this.onAnswer,
    this.onReviewDone,
  });
  final FlagQuestion question;
  final Widget progress;
  final ChallengeDifficulty difficulty;
  final ValueChanged<bool> onAnswer;
  final VoidCallback? onReviewDone;

  @override
  State<FlagTask> createState() => _FlagTaskState();
}

class _FlagTaskState extends State<FlagTask> {
  final _input = TextEditingController();
  bool _submitted = false;

  void _submit(bool correct) {
    if (_submitted) return;
    _submitted = true;
    widget.onAnswer(correct);
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Widget _choices() => LayoutBuilder(
    builder: (context, constraints) {
      final choices = widget.question.choices;
      final twoColumns =
          constraints.maxWidth >= 280 &&
          MediaQuery.textScalerOf(context).scale(14) <= 22;
      final step = twoColumns ? 2 : 1;
      return Column(
        children: [
          for (var start = 0; start < choices.length; start += step)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 8,
                  children: [
                    for (final choice in choices.skip(start).take(step))
                      Expanded(
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 6,
                            ),
                          ),
                          onPressed: () =>
                              _submit(choice == widget.question.answer),
                          child: Text(
                            choice.country,
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
        ],
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final flag = widget.question.answer;
    final reviewing = widget.onReviewDone != null;
    final answers = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (reviewing) ...[
          Semantics(
            liveRegion: true,
            label: '${flag.country}. ${flag.description}',
            excludeSemantics: true,
            child: Text(
              flag.description,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyLarge,
            ),
          ),
          const SizedBox(height: 20),
          FilledButton(
            onPressed: widget.onReviewDone,
            child: Text(
              context.strings.continuePractice,
              textAlign: TextAlign.center,
            ),
          ),
        ] else if (widget.difficulty == ChallengeDifficulty.extreme) ...[
          TextField(
            controller: _input,
            autocorrect: false,
            enableSuggestions: false,
            textInputAction: TextInputAction.done,
            decoration: InputDecoration(labelText: context.strings.countryName),
            onSubmitted: (text) {
              if (text.trim().isNotEmpty) _submit(flag.accepts(text));
            },
          ),
          const SizedBox(height: 12),
          ValueListenableBuilder(
            valueListenable: _input,
            builder: (context, value, child) => FilledButton(
              onPressed: value.text.trim().isEmpty
                  ? null
                  : () => _submit(flag.accepts(value.text)),
              child: child,
            ),
            child: Text(context.strings.check),
          ),
        ] else
          _choices(),
      ],
    );
    return LayoutBuilder(
      builder: (context, bounds) {
        final landscape =
            MediaQuery.orientationOf(context) == Orientation.landscape &&
            bounds.maxWidth >= 460;
        final compact = bounds.maxHeight < 540;
        final picture = Column(
          children: [
            widget.progress,
            SizedBox(height: compact ? 8 : 20),
            Text(
              reviewing ? flag.country : context.strings.flagQuestion,
              key: const ValueKey('flag-prompt'),
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            SizedBox(height: compact ? 10 : 18),
            ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: (bounds.maxHeight * .45).clamp(120, 288),
              ),
              child: Semantics(
                key: const ValueKey('flag-image'),
                label: reviewing ? null : flag.description,
                image: true,
                child: AspectRatio(
                  aspectRatio: 1.5,
                  child: CustomPaint(
                    painter: _FlagPainter(flag, context.palette.muted),
                  ),
                ),
              ),
            ),
          ],
        );
        return Padding(
          padding: EdgeInsets.fromLTRB(
            compact ? 12 : 24,
            8,
            compact ? 12 : 24,
            0,
          ),
          child: landscape
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: SingleChildScrollView(child: picture)),
                    const SizedBox(width: 20),
                    Expanded(
                      child: SingleChildScrollView(
                        key: ValueKey(reviewing),
                        child: answers,
                      ),
                    ),
                  ],
                )
              : SingleChildScrollView(
                  key: ValueKey(reviewing),
                  child: Column(
                    children: [
                      picture,
                      SizedBox(height: compact ? 14 : 22),
                      answers,
                      const SizedBox(height: 12),
                    ],
                  ),
                ),
        );
      },
    );
  }
}

class _FlagPainter extends CustomPainter {
  _FlagPainter(this.flag, this.border);
  final Color border;
  final CountryFlag flag;
  @override
  void paint(Canvas canvas, Size size) {
    for (var i = 0; i < flag.colors.length; i++) {
      final count = flag.colors.length;
      canvas.drawRect(
        flag.vertical
            ? Rect.fromLTWH(
                i * size.width / count,
                0,
                size.width / count,
                size.height,
              )
            : Rect.fromLTWH(
                0,
                i * size.height / count,
                size.width,
                size.height / count,
              ),
        Paint()..color = Color(flag.colors[i]),
      );
    }
    if (flag.disc != null) {
      canvas.drawCircle(
        Offset(
          size.width * (flag.id == FlagCountry.bangladesh ? .45 : .5),
          size.height / 2,
        ),
        size.height * .3,
        Paint()..color = Color(flag.disc!),
      );
    }
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..color = border
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
  }

  @override
  bool shouldRepaint(_FlagPainter old) =>
      old.flag != flag || old.border != border;
}
