import 'alarm.dart';

class SleepEntry {
  const SleepEntry({
    required this.occurrenceId,
    required this.wokeAt,
    required this.bedAt,
    required this.sleepQuality,
    required this.wakeQuality,
    this.occurrences = const [],
    this.bedSource = 'manual',
    this.wakeSource = 'alarm',
    this.separate = false,
  });
  final String occurrenceId;
  final DateTime wokeAt;
  final DateTime bedAt;
  final int? sleepQuality;
  final int? wakeQuality;
  final List<String> occurrences;
  final String bedSource, wakeSource;
  final bool separate;
  double get hours =>
      wokeAt.difference(bedAt).inMilliseconds / Duration.millisecondsPerHour;
  Map<String, Object?> toJson() => {
    'occurrenceId': occurrenceId,
    'wokeAt': wokeAt.millisecondsSinceEpoch,
    'bedAt': bedAt.millisecondsSinceEpoch,
    'sleepQuality': sleepQuality,
    'wakeQuality': wakeQuality,
    'occurrences': occurrences,
    'bedSource': bedSource,
    'wakeSource': wakeSource,
    'separate': separate,
  };
  // Legacy entries may lack one answer. A missing answer is not a 3/5.
  static int? rating(Object? value) =>
      value is int && value >= 1 && value <= 5 ? value : null;

  factory SleepEntry.fromJson(Map<String, dynamic> json) => SleepEntry(
    occurrenceId: json['occurrenceId'] as String,
    wokeAt: parseTimestamp(json['wokeAt'])!,
    bedAt: parseTimestamp(json['bedAt'])!,
    sleepQuality: rating(json['sleepQuality']),
    wakeQuality: rating(json['wakeQuality']),
    occurrences: (json['occurrences'] as List? ?? [])
        .whereType<String>()
        .toList(),
    bedSource: json['bedSource'] as String? ?? 'manual',
    wakeSource: json['wakeSource'] as String? ?? 'alarm',
    separate: json['separate'] == true,
  );
}

String voiceDurationLabel(int seconds) {
  final duration = Duration(seconds: seconds < 0 ? 0 : seconds);
  final minutes = (duration.inMinutes % 60).toString().padLeft(2, '0');
  final rest = (duration.inSeconds % 60).toString().padLeft(2, '0');
  return duration.inHours > 0
      ? '${duration.inHours}:$minutes:$rest'
      : '${duration.inMinutes}:$rest';
}

class VoiceNote {
  const VoiceNote({
    required this.file,
    required this.at,
    required this.seconds,
  });
  final String file;
  final DateTime at;
  final int seconds;
  Map<String, Object?> toJson() => {
    'file': file,
    'at': at.millisecondsSinceEpoch,
    'seconds': seconds,
  };
  factory VoiceNote.fromJson(Map<String, dynamic> json) => VoiceNote(
    file: json['file'] as String,
    at: parseTimestamp(json['at'])!,
    seconds: intValue(json['seconds'], 0),
  );
}
