import 'alarm.dart';

/// A proposal, never evidence of actual sleep or waking. A wake chain spans at
/// most three hours with at most 90 minutes between attempts. An alarm
/// created well after the last dismissal starts a fresh proposal.
class SleepSession {
  const SleepSession({
    required this.id,
    required this.occurrences,
    required this.lastEvent,
    this.bedtimeCandidate,
    this.firstStartedAt,
    this.latestSetupAt,
    this.previousDismissal,
  });
  final String id;
  final List<String> occurrences;
  final AlarmEvent lastEvent;
  final DateTime? bedtimeCandidate;
  final DateTime? firstStartedAt;
  // Even a short nap has an alarm setup, though it cannot imply bedtime.
  final DateTime? latestSetupAt;
  final DateTime? previousDismissal;

  SleepSession followedBy(SleepSession next) {
    final first = firstStartedAt ?? lastEvent.at;
    final second = next.firstStartedAt ?? next.lastEvent.at;
    final start = first.isBefore(second) ? first : second;
    final laterSetup = next.bedtimeCandidate;
    final earlierArmed = latestSetupAt, laterArmed = next.latestSetupAt;
    return SleepSession(
      id: id,
      occurrences: {...occurrences, ...next.occurrences}.toList(),
      lastEvent: next.lastEvent,
      bedtimeCandidate:
          bedtimeCandidate ??
          (laterSetup != null && laterSetup.isBefore(start)
              ? laterSetup
              : null),
      firstStartedAt: start,
      latestSetupAt:
          earlierArmed != null &&
              (laterArmed == null || earlierArmed.isAfter(laterArmed))
          ? earlierArmed
          : laterArmed,
      previousDismissal: next.previousDismissal ?? lastEvent.at,
    );
  }

  /// Resolve a clock reading only inside the gap before the last dismissal.
  /// Iterating the bounded interval in real minutes also handles midnight and
  /// skipped or repeated wall times when clocks change.
  DateTime? splitBedtime(int hour, int minute, DateTime wakeAt) {
    final previous = previousDismissal;
    if (previous == null) return null;
    final end = wakeAt.isBefore(lastEvent.at) ? wakeAt : lastEvent.at;
    final firstMinute =
        previous.millisecondsSinceEpoch ~/ Duration.millisecondsPerMinute;
    final lastMinute =
        end.millisecondsSinceEpoch ~/ Duration.millisecondsPerMinute;
    for (var i = firstMinute; i < lastMinute; i++) {
      final at = DateTime.fromMillisecondsSinceEpoch(
        i * Duration.millisecondsPerMinute,
      );
      if (at.hour == hour && at.minute == minute) return at;
    }
    return null;
  }

  static List<SleepSession> fromEvents(
    List<AlarmEvent> source, {
    Set<String> separateOccurrences = const {},
    bool Function(SleepSession previous, SleepSession current)? canJoin,
  }) {
    int byTime(AlarmEvent a, AlarmEvent b) {
      final time = a.at.compareTo(b.at);
      return time != 0 ? time : a.eventId.compareTo(b.eventId);
    }

    final events =
        source
            .where(
              (e) =>
                  !e.alarmId.startsWith('preview:') &&
                  (e.type == 'armed' || e.occurrenceId.isNotEmpty),
            )
            .toList()
          ..sort(byTime);
    final latestEnds = <String, AlarmEvent>{};
    final starts = <String, DateTime>{};
    final setups = <String, List<AlarmEvent>>{};
    for (final event in events) {
      if (event.type == 'fired' || event.type == 'ringing') {
        starts.putIfAbsent(event.occurrenceId, () => event.at);
      } else if (event.type == 'armed') {
        (setups[event.alarmId] ??= []).add(event);
      }
      if (const [
        'dismissed',
        'emergency',
        'emergency_dismissed',
      ].contains(event.type)) {
        latestEnds[event.occurrenceId] = event;
      }
    }
    final ends = latestEnds.values.toList()..sort(byTime);
    final result = <SleepSession>[];
    for (final end in ends) {
      final start = starts[end.occurrenceId] ?? end.at;
      final matching = setups[end.alarmId] ?? const <AlarmEvent>[];
      // Setting an alarm shortly before it rings is not evidence of bedtime.
      // Short sleeps need an explicit time in the review instead of this guess.
      final setup = matching
          .where(
            (e) =>
                !e.at.isAfter(start) &&
                start.difference(e.at) <= const Duration(hours: 36) &&
                (e.nextAt == null ||
                    e.nextAt!.difference(start).abs() <=
                        const Duration(minutes: 15)),
          )
          .lastOrNull;
      final armed =
          setup != null &&
              start.difference(setup.at) >= const Duration(hours: 3)
          ? setup
          : null;
      final current = SleepSession(
        id: end.occurrenceId,
        occurrences: [end.occurrenceId],
        lastEvent: end,
        bedtimeCandidate: armed?.at,
        firstStartedAt: start,
        latestSetupAt: setup?.at,
      );
      final previous = result.lastOrNull;
      final previousStart = previous?.firstStartedAt ?? previous?.lastEvent.at;
      // A can ring before B but finish after it, for example after a snooze.
      // Keep the first dismissal as the diary ID and bound the whole interval.
      final reversed = previousStart != null && start.isBefore(previousStart);
      final firstStart = reversed ? start : previousStart ?? start;
      // A replacement alarm can have a different ID. A synced history
      // can also lack the re-arm event entirely. Use the actual gap between
      // attempts, and honor a later setup as evidence of a separate nap.
      if (previous != null &&
          !separateOccurrences.contains(end.occurrenceId) &&
          !(reversed && separateOccurrences.contains(previous.id)) &&
          start.difference(previous.lastEvent.at) <=
              const Duration(minutes: 90) &&
          end.at.difference(firstStart) <= const Duration(hours: 3) &&
          (setup == null ||
              setup.at.difference(previous.lastEvent.at) <=
                  const Duration(minutes: 15)) &&
          (canJoin == null || canJoin(previous, current))) {
        result[result.length - 1] = previous.followedBy(current);
      } else {
        result.add(current);
      }
    }
    return result;
  }
}
