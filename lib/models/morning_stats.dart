import 'alarm.dart';

/// Subtract civil dates, regardless of how many hours were in either day.
int calendarDistance(DateTime to, DateTime from) => DateTime.utc(
  to.year,
  to.month,
  to.day,
).difference(DateTime.utc(from.year, from.month, from.day)).inDays;

DateTime calendarDay(DateTime at) => DateTime(at.year, at.month, at.day);

bool hasOffsetChange(DateTime from, DateTime until) {
  final offset = until.timeZoneOffset;
  for (
    var day = from;
    day.isBefore(until);
    day = day.add(const Duration(hours: 12))
  ) {
    if (day.timeZoneOffset != offset) return true;
  }
  return false;
}

/// Groups by the original occurrence, not by each subsequent snooze alarm.
class MorningStats {
  factory MorningStats(
    Iterable<AlarmEvent> source, {
    DateTime? from,
    DateTime? until,
  }) {
    final builder = MorningStatsBuilder(from: from, until: until);
    builder.add(source);
    return builder.finish();
  }
  MorningStats._();

  final outcomes = [0, 0, 0];
  final wakeMinutes = <({DateTime at, double value})>[];
  final snoozeDays = <DateTime, double>{};
  int snoozes = 0, normal = 0, challenge = 0;
  int unfinished = 0, unlinked = 0;
  // All archived rows, including setup and cancellation, before grouping.
  int eventCount = 0;
  final wakeSamples = <DateTime, int>{};
  int? snoozedMinutes = 0;
  DateTime? firstEvent;
  double? medianWakeMinutes;
  final wakeDays = <DateTime, double>{};
}

class _Wake {
  AlarmEvent? first, last;
  final transfers = <String, AlarmEvent>{};
  final rings = <String, AlarmEvent>{};

  // A re-fired alarm is not the start of the occurrence.
  bool get needsContext =>
      first == null &&
      (rings.isNotEmpty ||
          transfers.isNotEmpty ||
          last?.type == 'dismissed' ||
          (last?.snoozesUsed ?? 0) > 0 ||
          (last?.snoozedMinutes ?? 0) > 0);

  int? minutesIn(DateTime? from) {
    final ordered = transfers.values.toList()
      ..sort((a, b) => a.snoozesUsed.compareTo(b.snoozesUsed));
    var total = 0, previous = 0;
    for (var i = 0; i < ordered.length; i++) {
      final e = ordered[i];
      if (e.snoozesUsed != i + 1 ||
          e.snoozedMinutes <= previous ||
          (i > 0 && e.at.isBefore(ordered[i - 1].at)) ||
          (last != null && e.at.isAfter(last!.at))) {
        return null;
      }
      if (from == null || !e.at.isBefore(from)) {
        total += e.snoozedMinutes - previous;
      }
      previous = e.snoozedMinutes;
    }
    // A final counter can reveal a missing transfer even when no transfer
    // rows survived. Never infer the missing action's date from that counter.
    for (final e in [...rings.values, ?last]) {
      final n = e.snoozesUsed;
      if (n < 0 ||
          n > ordered.length ||
          e.snoozedMinutes != (n == 0 ? 0 : ordered[n - 1].snoozedMinutes) ||
          (n > 0 && ordered[n - 1].at.isAfter(e.at)) ||
          (n < ordered.length && (e == last || ordered[n].at.isBefore(e.at)))) {
        return null;
      }
    }
    return total;
  }
}

/// Reads the period first, then only keeps older evidence for open chains.
class MorningStatsBuilder {
  MorningStatsBuilder({this.from, this.until});
  final DateTime? from, until;
  final _groups = <(String, String), _Wake>{};
  final _unlinked = <String>{};
  DateTime? _firstEvent;
  int _eventCount = 0;

  bool get needsContext => _groups.values.any((g) => g.needsContext);

  void add(Iterable<AlarmEvent> events, {bool contextOnly = false}) {
    for (final e in events) {
      if (e.alarmId.startsWith('preview:') ||
          (until != null && !e.at.isBefore(until!))) {
        continue;
      }
      final before = from != null && e.at.isBefore(from!);
      if (!before) _eventCount++;
      if (!const {
        'fired',
        'ringing',
        'snoozed',
        'dismissed',
        'emergency',
        'emergency_dismissed',
        'timed_out',
        'missed',
      }.contains(e.type)) {
        continue;
      }
      if (e.alarmId.isEmpty || e.occurrenceId.isEmpty) {
        if (!before) _unlinked.add(e.eventId);
        continue;
      }
      if (!before && (_firstEvent == null || e.at.isBefore(_firstEvent!))) {
        _firstEvent = e.at.toLocal();
      }
      final key = (e.alarmId, e.occurrenceId);
      if (contextOnly && _groups[key]?.needsContext != true) continue;
      final wake = _groups.putIfAbsent(key, _Wake.new);
      switch (e.type) {
        case 'fired' || 'ringing':
          wake.rings[e.eventId] = e;
          if (e.snoozesUsed == 0 &&
              e.snoozedMinutes == 0 &&
              (wake.first == null || e.at.isBefore(wake.first!.at))) {
            wake.first = e;
          }
        case 'snoozed':
          wake.transfers[e.eventId] = e;
        default:
          final last = wake.last;
          if (!before &&
              (last == null ||
                  e.at.isAfter(last.at) ||
                  (e.at == last.at && e.eventId.compareTo(last.eventId) > 0))) {
            wake.last = e;
          }
      }
    }
  }

  MorningStats finish() {
    final stats = MorningStats._()
      ..eventCount = _eventCount
      ..firstEvent = _firstEvent
      ..unlinked = _unlinked.length;
    final counts = stats.wakeSamples;
    for (final group in _groups.values) {
      bool inPeriod(AlarmEvent e) => from == null || !e.at.isBefore(from!);
      final changes = group.transfers.values.where(inPeriod);
      final last = group.last;
      if (last == null) {
        if (changes.isEmpty && !group.rings.values.any(inPeriod)) continue;
        stats.unfinished++;
      }
      for (final e in changes) {
        stats.snoozes++;
        final day = calendarDay(e.at.toLocal());
        stats.snoozeDays[day] = (stats.snoozeDays[day] ?? 0) + 1;
      }
      final delta = group.minutesIn(from);
      if (delta == null) {
        stats.snoozedMinutes = null;
      } else if (stats.snoozedMinutes != null) {
        stats.snoozedMinutes = stats.snoozedMinutes! + delta;
      }
      if (last == null) continue;
      final category = switch (last.type) {
        'dismissed' => 0,
        'emergency' || 'emergency_dismissed' => 1,
        _ => 2,
      };
      stats.outcomes[category]++;
      if (category != 0) continue;
      if (last.exitKind == 'normal') stats.normal++;
      if (last.exitKind == 'challenge') stats.challenge++;
      final first = group.first;
      if (first == null || !last.at.isAfter(first.at)) continue;
      final minutes =
          last.at.difference(first.at).inMilliseconds /
          Duration.millisecondsPerMinute;
      stats.wakeMinutes.add((at: last.at, value: minutes));
      final day = calendarDay(last.at.toLocal());
      counts[day] = (counts[day] ?? 0) + 1;
      stats.wakeDays[day] = (stats.wakeDays[day] ?? 0) + minutes;
    }
    stats.wakeDays.updateAll((day, sum) => sum / counts[day]!);
    stats.wakeMinutes.sort((a, b) => a.at.compareTo(b.at));
    final samples = stats.wakeMinutes.map((e) => e.value).toList()..sort();
    if (samples.isNotEmpty) {
      stats.medianWakeMinutes =
          (samples[(samples.length - 1) ~/ 2] + samples[samples.length ~/ 2]) /
          2;
    }
    return stats;
  }
}
