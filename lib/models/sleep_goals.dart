/// Local, optional preferences. Absence means no goal, never a prescribed norm.
class SleepGoals {
  const SleepGoals({
    this.durationMinutes,
    this.bedMinute,
    this.wakeMinute,
    this.toleranceMinutes,
  });
  final int? durationMinutes, bedMinute, wakeMinute, toleranceMinutes;
  bool get hasSchedule =>
      (bedMinute != null || wakeMinute != null) && toleranceMinutes != null;
  SleepGoals withBedtime(int minute) => SleepGoals(
    durationMinutes: durationMinutes,
    bedMinute: minute,
    wakeMinute: wakeMinute,
    toleranceMinutes: toleranceMinutes,
  );

  bool get isEmpty => durationMinutes == null && !hasSchedule;
  Map<String, Object?> toJson() => {
    'durationMinutes': durationMinutes,
    'bedMinute': bedMinute,
    'wakeMinute': wakeMinute,
    'toleranceMinutes': toleranceMinutes,
  };
  factory SleepGoals.fromJson(Map<String, dynamic> value) {
    int? valid(String key, int min, int max) {
      final n = value[key];
      return n is int && n >= min && n <= max ? n : null;
    }

    return SleepGoals(
      durationMinutes: valid('durationMinutes', 1, 1440),
      bedMinute: valid('bedMinute', 0, 1439),
      wakeMinute: valid('wakeMinute', 0, 1439),
      toleranceMinutes: valid('toleranceMinutes', 0, 720),
    );
  }

  /// Only require saved offsets and estimates for the selected goals.
  (int?, int?) deviations({
    required DateTime asleep,
    required DateTime awake,
    required int? latency,
    required Map? zone,
  }) {
    int? distance(DateTime at, int? goal, String offsetKey, String timeKey) {
      final offset = zone?[offsetKey];
      if (goal == null ||
          offset is! int ||
          zone?[timeKey] != at.millisecondsSinceEpoch) {
        return null;
      }
      final local = wallTime(at, offset);
      return clockDistance(local.hour * 60 + local.minute, goal);
    }

    return (
      latency == null || zone?['bedAt'] != asleep.millisecondsSinceEpoch
          ? null
          : distance(
              estimatedBedtime(asleep, latency),
              bedMinute,
              'bedOffsetMinutes',
              'bedtimeAt',
            ),
      distance(awake, wakeMinute, 'wakeOffsetMinutes', 'wakeAt'),
    );
  }

  /// Wall-clock regularity wraps at midnight; actual duration uses instants.
  static int clockDistance(int a, int b) {
    final difference = (a - b).abs() % 1440;
    return difference <= 720 ? difference : 1440 - difference;
  }

  static DateTime estimatedBedtime(DateTime fellAsleep, int latencyMinutes) =>
      fellAsleep.subtract(Duration(minutes: latencyMinutes));

  /// A UTC container for a saved wall clock, not an instant to use for duration.
  static DateTime wallTime(DateTime instant, int offsetMinutes) =>
      instant.toUtc().add(Duration(minutes: offsetMinutes));

  static String clock(int minutes) =>
      '${(minutes ~/ 60).toString().padLeft(2, '0')}:${(minutes % 60).toString().padLeft(2, '0')}';
}
