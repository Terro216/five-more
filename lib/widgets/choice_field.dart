import 'package:flutter/material.dart';

/// Keep the current value in place and reveal choices directly below it.
class ChoiceField<T extends Object> extends StatefulWidget {
  const ChoiceField({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
  });
  final String label;
  final T value;
  final Map<T, String> options;
  final ValueChanged<T>? onChanged;

  @override
  State<ChoiceField<T>> createState() => _ChoiceFieldState<T>();
}

class _ChoiceFieldState<T extends Object> extends State<ChoiceField<T>> {
  bool _open = false;
  final _first = GlobalKey();

  void _toggle() {
    setState(() => _open = !_open);
    if (!_open) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_open) return;
      // Large lists should start with the first choice below the field.
      final anchor = widget.options.length > 4
          ? _first.currentContext
          : context;
      if (anchor == null) return;
      Scrollable.ensureVisible(
        anchor,
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 180),
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    });
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Semantics(
        button: true,
        expanded: _open,
        enabled: widget.onChanged != null,
        child: InkWell(
          onTap: widget.onChanged == null ? null : _toggle,
          child: InputDecorator(
            decoration: InputDecoration(
              labelText: widget.label,
              enabled: widget.onChanged != null,
              suffixIcon: Icon(_open ? Icons.expand_less : Icons.expand_more),
            ),
            child: Text(
              widget.options[widget.value] ?? '',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ),
      if (_open)
        for (final option in widget.options.entries)
          ListTile(
            key: option.key == widget.options.keys.first ? _first : null,
            title: Text(option.value),
            selected: widget.value == option.key,
            trailing: widget.value == option.key
                ? const Icon(Icons.check_rounded)
                : null,
            onTap: widget.onChanged == null
                ? null
                : () {
                    _toggle();
                    if (option.key != widget.value) {
                      widget.onChanged!(option.key);
                    }
                  },
          ),
    ],
  );
}
