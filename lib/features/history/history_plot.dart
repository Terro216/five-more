import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/theme.dart';
import '../../l10n/strings.dart';
import '../../models/morning_stats.dart';

String chartDecimal(num value) =>
    value > 0 && value < 0.05 ? '< ${appDecimal(0.1)}' : appDecimal(value);

/// Keep the plot geometry in its original units. Convert only for display.
enum PlotDuration {
  hours(60),
  minutes(1);

  const PlotDuration(this.minutesPerUnit);
  final int minutesPerUnit;

  String valueLabel(double value) {
    // Match the diary even when the end of a sleep includes seconds.
    final elapsed = (value * minutesPerUnit * Duration.millisecondsPerMinute)
        .round();
    return appDuration((elapsed / Duration.millisecondsPerMinute).ceil());
  }

  String tickLabel(double value) {
    final minutes = (value * minutesPerUnit).round();
    return '${minutes ~/ 60}:${(minutes % 60).toString().padLeft(2, '0')}';
  }
}

typedef ChartPoint = ({DateTime day, String label, double value});

/// Keep whole dates apart and spread episodes on the same day inside its slot.
List<double> plotPositions(List<ChartPoint> points, {bool bars = false}) {
  if (points.isEmpty) return [];
  if (bars) {
    return List.generate(points.length, (i) => (i + .5) / points.length);
  }
  final span = max(1, calendarDistance(points.last.day, points.first.day) + 1);
  final positions = <double>[];
  var i = 0;
  while (i < points.length) {
    final day = points[i].day;
    var end = i + 1;
    while (end < points.length && calendarDistance(points[end].day, day) == 0) {
      end++;
    }
    final offset = calendarDistance(day, points.first.day);
    for (var j = i; j < end; j++) {
      positions.add((offset + (j - i + .5) / (end - i)) / span);
    }
    i = end;
  }
  return positions;
}

class DataPlot extends StatefulWidget {
  const DataPlot({
    super.key,
    required this.points,
    required this.unit,
    required this.color,
    this.bars = false,
    this.lastDay,
    this.ceiling,
    this.floor = 0,
    this.target,
    this.duration,
    this.connect = true,
  });
  final List<ChartPoint> points;
  final String unit;
  final Color color;
  final bool bars;
  final DateTime? lastDay;
  final double? ceiling;
  final double floor;
  final double? target;
  final PlotDuration? duration;
  final bool connect;
  @override
  State<DataPlot> createState() => _DataPlotState();
}

class _DataPlotState extends State<DataPlot> {
  int? _selected;
  bool _focused = false;
  @override
  void didUpdateWidget(DataPlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(oldWidget.points, widget.points) ||
        oldWidget.unit != widget.unit ||
        oldWidget.duration != widget.duration) {
      _selected = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final points = widget.points;
    if (points.isEmpty) return const SizedBox.shrink();
    final locations = plotPositions(points, bars: widget.bars);
    final peak = widget.bars
        ? points.reduce((a, b) => a.value >= b.value ? a : b)
        : points.last;
    final index =
        _selected ?? (widget.bars ? points.indexOf(peak) : points.length - 1);
    String formatted(double value) {
      final duration = widget.duration;
      if (duration != null) return duration.valueLabel(value);
      final text = widget.bars || widget.floor == 1
          ? value.toStringAsFixed(0)
          : chartDecimal(value);
      return '$text ${widget.unit}';
    }

    String description(int i) {
      final point = points[i];
      if (widget.bars && point.value == 0) {
        return '${point.label} · ${context.strings.noSnoozeRecords}';
      }
      return '${point.label} · ${formatted(point.value)}';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Focus(
          onFocusChange: (value) => setState(() => _focused = value),
          onKeyEvent: (_, event) {
            if (event is KeyUpEvent) return KeyEventResult.ignored;
            final delta = switch (event.logicalKey) {
              LogicalKeyboardKey.arrowLeft => -1,
              LogicalKeyboardKey.arrowRight => 1,
              _ => 0,
            };
            if (delta == 0) return KeyEventResult.ignored;
            setState(
              () => _selected = (index + delta).clamp(0, points.length - 1),
            );
            return KeyEventResult.handled;
          },
          child: Text(
            widget.duration != null &&
                    MediaQuery.textScalerOf(context).scale(320) >
                        MediaQuery.sizeOf(context).width
                ? '${points[index].label}\n${formatted(points[index].value)}'
                : description(index),
            style: TextStyle(
              color: widget.color,
              decoration: _focused ? TextDecoration.underline : null,
            ),
          ),
        ),
        if (widget.target != null)
          Text(
            context.strings.targetLine(formatted(widget.target!)),
            style: TextStyle(color: context.palette.morning, fontSize: 12),
          ),
        const SizedBox(height: 8),
        Semantics(
          label: widget.unit,
          value: description(index),
          increasedValue: index < points.length - 1
              ? description(index + 1)
              : null,
          decreasedValue: index > 0 ? description(index - 1) : null,
          onIncrease: index < points.length - 1
              ? () => setState(() => _selected = index + 1)
              : null,
          onDecrease: index > 0
              ? () => setState(() => _selected = index - 1)
              : null,
          child: LayoutBuilder(
            builder: (context, constraints) => GestureDetector(
              onTapDown: (event) {
                final x =
                    (event.localPosition.dx - 46) /
                    max(1, constraints.maxWidth - 58);
                var nearest = 0;
                for (var i = 1; i < locations.length; i++) {
                  if ((locations[i] - x).abs() <
                      (locations[nearest] - x).abs()) {
                    nearest = i;
                  }
                }
                setState(() => _selected = nearest);
              },
              child: CustomPaint(
                size: Size(constraints.maxWidth, 140),
                painter: _PlotPainter(
                  points,
                  locations,
                  widget.color,
                  widget.bars,
                  widget.ceiling,
                  widget.floor,
                  index,
                  widget.target,
                  widget.duration,
                  widget.connect,
                  context.palette,
                ),
              ),
            ),
          ),
        ),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Flexible(
              child: Text(
                appShortDate(points.first.day),
                style: TextStyle(color: context.palette.muted, fontSize: 12),
              ),
            ),
            Flexible(
              child: Text(
                appShortDate(widget.lastDay ?? points.last.day),
                textAlign: TextAlign.end,
                style: TextStyle(color: context.palette.muted, fontSize: 12),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _PlotPainter extends CustomPainter {
  _PlotPainter(
    this.points,
    this.locations,
    this.color,
    this.bars,
    this.ceiling,
    this.floor,
    this.selected,
    this.target,
    this.duration,
    this.connect,
    this.palette,
  );
  final List<ChartPoint> points;
  final Color color;
  final bool bars;
  final double? ceiling;
  final double floor;
  final int selected;
  final double? target;
  final PlotDuration? duration;
  final bool connect;
  final AppPalette palette;
  final List<double> locations;
  @override
  void paint(Canvas canvas, Size size) {
    final high =
        ceiling ??
        max(target ?? 0, max(1.0, points.map((p) => p.value).reduce(max)));
    const left = 46.0;
    final width = size.width - left - 12;
    final height = size.height - 16;
    for (var i = 0; i < 3; i++) {
      final y = 8 + height * i / 2;
      canvas.drawLine(
        Offset(left, y),
        Offset(size.width, y),
        Paint()..color = palette.muted.withValues(alpha: .18),
      );
      final tick = floor + (high - floor) * (1 - i / 2);
      if (bars && tick != tick.roundToDouble()) continue;
      final text = TextPainter(
        text: TextSpan(
          text:
              duration?.tickLabel(tick) ??
              (tick == tick.roundToDouble()
                  ? tick.toStringAsFixed(0)
                  : appDecimal(tick)),
          style: TextStyle(
            color: palette.muted,
            fontSize: 12,
            fontFamily: 'Roboto',
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      canvas.save();
      canvas.translate(0, y - text.height / 2);
      canvas.scale(min(1.0, (left - 4) / max(1, text.width)), 1.0);
      text.paint(canvas, Offset.zero);
      canvas.restore();
      text.dispose();
    }
    if (target != null) {
      final y = 8 + height * (1 - target! / high);
      canvas.drawLine(
        Offset(left, y),
        Offset(left + width, y),
        Paint()
          ..color = palette.morning
          ..strokeWidth = 2,
      );
    }
    final path = Path();
    final selectedPaint = Paint()..color = color;
    final mutedPaint = Paint()..color = color.withValues(alpha: .55);
    for (var i = 0; i < points.length; i++) {
      final x = left + width * locations[i];
      final y =
          8 +
          height *
              (1 - ((points[i].value - floor) / (high - floor)).clamp(0, 1));
      if (bars) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTRB(
              x - width / points.length * .3,
              y,
              x + width / points.length * .3,
              8 + height,
            ),
            const Radius.circular(3),
          ),
          i == selected ? selectedPaint : mutedPaint,
        );
      } else {
        if (i == 0 || calendarDistance(points[i].day, points[i - 1].day) != 1) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
        canvas.drawCircle(Offset(x, y), i == selected ? 5 : 2.5, selectedPaint);
      }
    }
    if (!bars && connect) {
      canvas.drawPath(
        path,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }
  }

  @override
  bool shouldRepaint(_PlotPainter old) =>
      selected != old.selected ||
      color != old.color ||
      palette != old.palette ||
      bars != old.bars ||
      ceiling != old.ceiling ||
      floor != old.floor ||
      target != old.target ||
      duration != old.duration ||
      connect != old.connect ||
      !listEquals(points, old.points);
}
