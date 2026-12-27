import 'package:flutter/material.dart';

import '../l10n/strings.dart';

/// An invalid edit remains visible and blocks the owning form; it is never
/// silently rounded or clamped into a different saved value.
class ExactSlider extends StatefulWidget {
  const ExactSlider({
    super.key,
    required this.label,
    required this.unit,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.sliderMax,
    this.steps,
    this.enabled = true,
    this.onValidityChanged,
  });
  final String label, unit;
  final int value, min, max;
  final int? sliderMax;

  /// Optional increasing stops for the thumb. Text input keeps the full range.
  final List<int>? steps;
  final bool enabled;
  final ValueChanged<int> onChanged;
  final ValueChanged<bool>? onValidityChanged;
  @override
  State<ExactSlider> createState() => _ExactSliderState();
}

class _ExactSliderState extends State<ExactSlider> {
  late final _text = TextEditingController(text: '${widget.value}');
  bool _valid = true;
  @override
  void didUpdateWidget(ExactSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A changed parent limit retires any validation against the old range.
    if (oldWidget.max != widget.max ||
        (oldWidget.value != widget.value && _text.text != '${widget.value}')) {
      _text.text = '${widget.value}';
      _valid = true;
    }
  }

  void _validate(String raw) {
    final value = RegExp(r'^\d+$').hasMatch(raw) ? int.tryParse(raw) : null;
    final valid = value != null && value >= widget.min && value <= widget.max;
    setState(() => _valid = valid);
    widget.onValidityChanged?.call(valid);
    if (valid) widget.onChanged(value);
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final sliderMax = widget.sliderMax ?? widget.max;
    final steps = widget.steps;
    final value = widget.value.clamp(widget.min, sliderMax);
    final position = steps == null
        ? value
        : steps.indexWhere((step) => step >= value);
    final divisions = steps == null ? sliderMax - widget.min : steps.length - 1;
    int toValue(double v) => steps == null ? v.round() : steps[v.round()];
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _text,
            enabled: widget.enabled,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(
              labelText: widget.label,
              suffixText: widget.unit,
              errorText: _valid
                  ? null
                  : context.strings.wholeNumberFromTo(widget.min, widget.max),
            ),
            style: const TextStyle(fontSize: 24),
            onChanged: _validate,
          ),
          Slider(
            value: position.toDouble(),
            min: steps == null ? widget.min.toDouble() : 0,
            max: steps == null
                ? sliderMax.toDouble()
                : (steps.length - 1).toDouble(),
            divisions: divisions > 0 ? divisions : null,
            semanticFormatterCallback: (v) =>
                '${v == position ? widget.value : toValue(v)} ${widget.unit}',
            label: '${widget.value} ${widget.unit}',
            onChanged: widget.enabled && divisions > 0
                ? (v) {
                    final value = toValue(v);
                    _text.text = '$value';
                    setState(() => _valid = true);
                    widget.onValidityChanged?.call(true);
                    widget.onChanged(value);
                  }
                : null,
          ),
        ],
      ),
    );
  }
}
