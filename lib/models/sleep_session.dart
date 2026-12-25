import 'alarm.dart';

/// A proposal, never evidence of actual sleep or waking. A wake chain spans at
/// most three hours with at most 90 minutes between attempts. Distinct alarms
/// prepared before the chain can join it; a newly set daytime nap cannot.
class SleepSession {
  const SleepSession({
    required this.id,
    required this.occurrences,
    required this.lastEvent,
    this.bedtimeCandidate,
    this.firstStartedAt,
  });
  final String id;
  final List<String> occurrences;
  final AlarmEvent lastEvent;
  final DateTime? bedtimeCandidate;
  final DateTime? firstStartedAt;

  static List<SleepSession> fromEvents(
    List<AlarmEvent> source, {
    Set<String> separateOccurrences = const {},
  }) {
    final events =
        source.where((e) => !e.alarmId.startsWith('preview:')).toList()
          ..sort((a, b) => a.at.compareTo(b.at));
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
    final ends = latestEnds.values.toList()
      ..sort((a, b) => a.at.compareTo(b.at));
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
      final previous = result.lastOrNull;
      final previousStart = previous?.firstStartedAt ?? previous?.lastEvent.at;
      // A can ring before B but finish after it, for example after a snooze.
      // Keep the first dismissal as the diary ID and bound the whole interval.
      final reversed = previousStart != null && start.isBefore(previousStart);
      final firstStart = reversed ? start : previousStart ?? start;
      final rearmed =
          previous != null &&
          setup != null &&
          end.alarmId == previous.lastEvent.alarmId &&
          !setup.at.isBefore(previous.lastEvent.at) &&
          setup.at.difference(previous.lastEvent.at) <=
              const Duration(minutes: 15) &&
          setup.nextAt != null &&
          setup.nextAt!.isAfter(previous.lastEvent.at) &&
          !setup.nextAt!.isAfter(
            previous.lastEvent.at.add(const Duration(minutes: 90)),
          );
      final preparedOtherAlarm =
          previous != null &&
          end.alarmId != previous.lastEvent.alarmId &&
          (setup == null || setup.at.isBefore(firstStart));
      final close =
          previous != null &&
          !(reversed && separateOccurrences.contains(previous.id)) &&
          start.difference(previous.lastEvent.at) <=
              const Duration(minutes: 90) &&
          end.at.difference(firstStart) <= const Duration(hours: 3);
      if (previous != null &&
          !separateOccurrences.contains(end.occurrenceId) &&
          close &&
          (rearmed || preparedOtherAlarm)) {
        result[result.length - 1] = SleepSession(
          id: previous.id,
          occurrences: {...previous.occurrences, end.occurrenceId}.toList(),
          lastEvent: end,
          bedtimeCandidate:
              previous.bedtimeCandidate ??
              (armed != null && armed.at.isBefore(firstStart)
                  ? armed.at
                  : null),
          firstStartedAt: firstStart,
        );
      } else {
        result.add(
          SleepSession(
            id: end.occurrenceId,
            occurrences: [end.occurrenceId],
            lastEvent: end,
            bedtimeCandidate: armed?.at,
            firstStartedAt: start,
          ),
        );
      }
    }
    return result;
  }
}
