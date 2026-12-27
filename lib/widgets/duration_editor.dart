import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/theme.dart';
import '../l10n/strings.dart';

/// Durations never use a day period, and can include exactly 24 hours.
Future<int?> editDuration(
  BuildContext context, {
  required String title,
  required int initial,
  required int max,
  int min = 0,
}) => showModalBottomSheet<int>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (context) =>
      _DurationEditor(title: title, initial: initial, min: min, max: max),
);

class _DurationEditor extends StatefulWidget {
  const _DurationEditor({
    required this.title,
    required this.initial,
    required this.min,
    required this.max,
  });
  final String title;
  final int initial, min, max;

  @override
  State<_DurationEditor> createState() => _DurationEditorState();
}

class _DurationEditorState extends State<_DurationEditor> {
  late final _hours = TextEditingController(text: '${widget.initial ~/ 60}');
  late final _minutes = TextEditingController(
    text: (widget.initial % 60).toString().padLeft(2, '0'),
  );

  int? get _total {
    final h = int.tryParse(_hours.text), m = int.tryParse(_minutes.text);
    if (h == null || m == null || m >= 60) return null;
    final value = h * 60 + m;
    return value >= widget.min && value <= widget.max ? value : null;
  }

  @override
  void dispose() {
    _hours.dispose();
    _minutes.dispose();
    super.dispose();
  }

  Widget _unit(bool hours) {
    final controller = hours ? _hours : _minutes;
    final label = hours ? context.strings.hours : context.strings.minutes;
    Widget step(int delta) {
      final next = (_total ?? widget.initial) + delta * (hours ? 60 : 5);
      return IconButton(
        tooltip: '$label ${delta > 0 ? "+" : "−"}${hours ? 1 : 5}',
        onPressed: next < widget.min || next > widget.max
            ? null
            : () {
                setState(() {
                  _hours.text = '${next ~/ 60}';
                  _minutes.text = (next % 60).toString().padLeft(2, '0');
                });
              },
        icon: Icon(delta > 0 ? Icons.add : Icons.remove),
      );
    }

    return Expanded(
      child: Column(
        children: [
          step(1),
          TextField(
            key: ValueKey(hours ? 'duration-hours' : 'duration-minutes'),
            controller: controller,
            keyboardType: TextInputType.number,
            textInputAction: hours
                ? TextInputAction.next
                : TextInputAction.done,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(2),
            ],
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.headlineLarge
                ?.copyWith(color: context.palette.morning),
            decoration: InputDecoration(labelText: label),
            onTap: () => controller.selection = TextSelection(
              baseOffset: 0,
              extentOffset: controller.text.length,
            ),
            onChanged: (_) => setState(() {}),
          ),
          step(-1),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
    child: SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.title, style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 8),
            Row(
              children: [_unit(true), const SizedBox(width: 16), _unit(false)],
            ),
            if (_total == null)
              Text(
                context.strings.durationRange(
                  appDuration(widget.min),
                  appDuration(widget.max),
                ),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _total == null
                  ? null
                  : () => Navigator.pop(context, _total),
              child: Text(context.strings.done),
            ),
          ],
        ),
      ),
    ),
  );
}
