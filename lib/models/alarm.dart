import 'dart:math';

import '../features/challenges/challenge_models.dart';
import '../l10n/strings.dart';
import 'background_frame.dart';

String newAlarmId() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

DateTime? parseTimestamp(Object? value) {
  if (value is num) return DateTime.fromMillisecondsSinceEpoch(value.toInt());
  if (value is String) return DateTime.tryParse(value)?.toLocal();
  return null;
}

DateTime? parseNextTimestamp(Object? value) =>
    value is num && value <= 0 ? null : parseTimestamp(value);

int intValue(Object? value, int fallback) =>
    value is num ? value.toInt() : fallback;

Map<String, String> get alarmSounds => {
  'system': appStrings.systemAlarmSound,
  'classic': appStrings.classicRing,
  'sunrise': appStrings.gentleSunrise,
  'arcade': appStrings.arcadeMorning,
  'pulse': appStrings.pulse,
};

class Alarm {
  const Alarm({
    required this.id,
    required this.hour,
    required this.minute,
    this.title = '',
    this.dismissalMode = 'challenge',
    this.vibration = true,
    this.deleteAfterDismiss = false,
    this.configurationId = '',
    this.weekdays = const [],
    this.enabled = true,
    this.snoozeMinutes = 5,
    this.maxSnoozes = 3,
    this.snoozeBudgetMinutes,
    this.volumeRampSeconds = 10,
    this.armedAt,
    this.challengeKind = ChallengeKind.math,
    this.difficulty = ChallengeDifficulty.medium,
    this.escalateOnSnooze = false,
    this.moveSnoozeButton = false,
    this.nextAt,
    this.oneShotAt,
    this.mixOrder = const [],
    this.qrValue = '',
    this.nfcDigest = '',
    this.background = '',
    this.backgroundFrame = const BackgroundFrame(),
    this.sound = 'system',
    this.soundLabel = '',
  });

  factory Alarm.fresh() => Alarm(
    id: newAlarmId(),
    hour: 7,
    minute: 30,
    weekdays: const [1, 2, 3, 4, 5],
    difficulty: ChallengeDifficulty.easy,
    dismissalMode: 'normal',
    snoozeBudgetMinutes: 15,
  );

  final String id;
  final int hour;
  final int minute;
  final String title;
  final String dismissalMode;
  bool get requiresChallenge => dismissalMode == 'challenge';
  final bool vibration;
  final bool deleteAfterDismiss;
  final String configurationId;
  final List<int> weekdays;
  final bool enabled;
  final int snoozeMinutes;
  // Kept only to migrate configurations written before minute budgets.
  final int maxSnoozes;
  final int? snoozeBudgetMinutes;
  int get snoozeBudget => snoozeBudgetMinutes ?? maxSnoozes * snoozeMinutes;
  final int volumeRampSeconds;
  final DateTime? armedAt;
  final ChallengeKind challengeKind;
  final ChallengeDifficulty difficulty;
  final bool escalateOnSnooze;
  final bool moveSnoozeButton;
  final DateTime? nextAt;
  final DateTime? oneShotAt;
  final List<ChallengeKind> mixOrder;
  final String qrValue;
  final String nfcDigest;
  bool uses(ChallengeKind kind) =>
      requiresChallenge &&
      (challengeKind == kind ||
          (challengeKind == ChallengeKind.mixed && mixOrder.contains(kind)));
  bool get fixedChallenge =>
      challengeKind == ChallengeKind.qr ||
      challengeKind == ChallengeKind.nfc ||
      (challengeKind == ChallengeKind.mixed &&
          mixOrder.isNotEmpty &&
          mixOrder.every(
            (k) => k == ChallengeKind.qr || k == ChallengeKind.nfc,
          ));
  final String background;
  final BackgroundFrame backgroundFrame;
  final String sound;
  final String soundLabel;

  String get timeLabel => appClock(hour, minute);
  String get displaySound =>
      alarmSounds[sound] ??
      (soundLabel.trim().isEmpty ? appStrings.customAudio : soundLabel.trim());
  String get displayTitle =>
      id.startsWith('preview:') ? appStrings.testAlarmLabel : title.trim();
  String get systemTitle =>
      displayTitle.isEmpty ? appStrings.alarmFor(timeLabel) : displayTitle;
  String get repeatLabel => alarmRepeatLabel(this);

  /// Use the native occurrence's counter, so reopening Flutter cannot lower
  /// the level. The saved difficulty always remains the first-ring baseline.
  ChallengeDifficulty difficultyForSnoozes(int snoozesUsed) {
    if (!escalateOnSnooze) return difficulty;
    final level =
        (difficulty.index +
                snoozesUsed.clamp(0, ChallengeDifficulty.values.length - 1))
            .clamp(0, ChallengeDifficulty.values.length - 1);
    return ChallengeDifficulty.values[level];
  }

  static bool _sameDays(List<int> actual, List<int> expected) =>
      actual.length == expected.length && expected.every(actual.contains);

  /// A calendar calculation, deliberately avoiding Duration(days: 1), which
  /// would drift local wall-clock time across daylight-saving transitions.
  DateTime nextOccurrence(DateTime now) {
    if (oneShotAt != null && weekdays.isEmpty) return oneShotAt!;
    final localNow = now.toLocal();
    for (var offset = 0; offset <= 7; offset++) {
      final candidate = DateTime(
        localNow.year,
        localNow.month,
        localNow.day + offset,
        hour,
        minute,
      );
      if (!candidate.isAfter(localNow)) continue;
      if (weekdays.isEmpty || weekdays.contains(candidate.weekday)) {
        return candidate;
      }
    }
    throw StateError('Alarm must have valid weekdays');
  }

  Alarm copyWith({
    int? hour,
    int? minute,
    String? title,
    String? dismissalMode,
    bool? vibration,
    bool? deleteAfterDismiss,
    String? configurationId,
    List<int>? weekdays,
    bool? enabled,
    int? snoozeMinutes,
    int? maxSnoozes,
    int? snoozeBudgetMinutes,
    int? volumeRampSeconds,
    DateTime? armedAt,
    ChallengeKind? challengeKind,
    ChallengeDifficulty? difficulty,
    bool? escalateOnSnooze,
    bool? moveSnoozeButton,
    DateTime? nextAt,
    bool clearNextAt = false,
    DateTime? oneShotAt,
    bool clearOneShotAt = false,
    List<ChallengeKind>? mixOrder,
    String? qrValue,
    String? nfcDigest,
    String? background,
    BackgroundFrame? backgroundFrame,
    String? sound,
    String? soundLabel,
  }) => Alarm(
    id: id,
    oneShotAt: clearOneShotAt || (weekdays ?? this.weekdays).isNotEmpty
        ? null
        : oneShotAt ?? this.oneShotAt,
    mixOrder: List.unmodifiable(mixOrder ?? this.mixOrder),
    qrValue: qrValue ?? this.qrValue,
    nfcDigest: nfcDigest ?? this.nfcDigest,
    background: background ?? this.background,
    backgroundFrame: backgroundFrame ?? this.backgroundFrame,
    sound: sound ?? this.sound,
    soundLabel: soundLabel ?? this.soundLabel,
    hour: hour ?? this.hour,
    minute: minute ?? this.minute,
    title: title ?? this.title,
    dismissalMode: dismissalMode ?? this.dismissalMode,
    vibration: vibration ?? this.vibration,
    deleteAfterDismiss:
        (weekdays ?? this.weekdays).isEmpty &&
        (deleteAfterDismiss ?? this.deleteAfterDismiss),
    configurationId: configurationId ?? this.configurationId,
    weekdays: List.unmodifiable(weekdays ?? this.weekdays),
    enabled: enabled ?? this.enabled,
    snoozeMinutes: snoozeMinutes ?? this.snoozeMinutes,
    maxSnoozes: maxSnoozes ?? this.maxSnoozes,
    snoozeBudgetMinutes: snoozeBudgetMinutes ?? this.snoozeBudgetMinutes,
    volumeRampSeconds: volumeRampSeconds ?? this.volumeRampSeconds,
    armedAt: armedAt ?? this.armedAt,
    challengeKind: challengeKind ?? this.challengeKind,
    difficulty: difficulty ?? this.difficulty,
    escalateOnSnooze: escalateOnSnooze ?? this.escalateOnSnooze,
    moveSnoozeButton: moveSnoozeButton ?? this.moveSnoozeButton,
    nextAt: clearNextAt ? null : nextAt ?? this.nextAt,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'oneShotAt': oneShotAt?.millisecondsSinceEpoch,
    'mixOrder': mixOrder.map((kind) => kind.name).toList(),
    'qrValue': qrValue,
    if (nfcDigest.isNotEmpty) 'nfcDigest': nfcDigest,
    'background': background,
    'backgroundFrame': backgroundFrame.toJson(),
    'sound': sound,
    'soundLabel': soundLabel,
    'hour': hour,
    'minute': minute,
    'title': title,
    'dismissalMode': dismissalMode,
    'vibration': vibration,
    'deleteAfterDismiss': weekdays.isEmpty && deleteAfterDismiss,
    'configurationId': configurationId,
    'weekdays': weekdays,
    'enabled': enabled,
    'snoozeMinutes': snoozeMinutes,
    'maxSnoozes': maxSnoozes,
    'snoozeBudgetMinutes': snoozeBudget,
    'volumeRampSeconds': volumeRampSeconds,
    'armedAt': armedAt?.millisecondsSinceEpoch,
    'challengeKind': challengeKind.name,
    'difficulty': difficulty.name,
    'escalateOnSnooze': escalateOnSnooze,
    'moveSnoozeButton': moveSnoozeButton,
    if (nextAt != null) 'nextAt': nextAt!.millisecondsSinceEpoch,
  };

  factory Alarm.fromJson(Map<String, dynamic> json) {
    final weekdays =
        (json['weekdays'] as List? ?? const [])
            .whereType<num>()
            .map((day) => day.toInt())
            .where((day) => day >= 1 && day <= 7)
            .toSet()
            .toList()
          ..sort();
    return Alarm(
      id: json['id'] as String,
      oneShotAt: parseNextTimestamp(json['oneShotAt']),
      mixOrder: (json['mixOrder'] as List? ?? [])
          .whereType<String>()
          .map(
            (name) => ChallengeKind.values
                .where((k) => k.name == name && k != ChallengeKind.mixed)
                .firstOrNull,
          )
          .whereType<ChallengeKind>()
          .take(12)
          .toList(),
      qrValue: json['qrValue'] as String? ?? '',
      nfcDigest: json['nfcDigest'] as String? ?? '',
      background: validBackgroundName(json['background'])
          ? json['background'] as String
          : '',
      backgroundFrame: BackgroundFrame.fromJson(json['backgroundFrame']),
      sound: json['sound'] as String? ?? 'system',
      soundLabel: json['soundLabel'] as String? ?? '',
      hour: intValue(json['hour'], 7).clamp(0, 23),
      minute: intValue(json['minute'], 30).clamp(0, 59),
      title: json['title'] as String? ?? '',
      dismissalMode: json['dismissalMode'] == 'normal' ? 'normal' : 'challenge',
      vibration: json['vibration'] != false,
      deleteAfterDismiss:
          weekdays.isEmpty && json['deleteAfterDismiss'] == true,
      configurationId: json['configurationId'] as String? ?? '',
      weekdays: weekdays,
      enabled: json['enabled'] == true,
      snoozeMinutes: intValue(json['snoozeMinutes'], 5).clamp(1, 30),
      maxSnoozes: intValue(json['maxSnoozes'], 3).clamp(0, 10),
      snoozeBudgetMinutes: json['snoozeBudgetMinutes'] is num
          ? intValue(json['snoozeBudgetMinutes'], 15).clamp(0, 300)
          : null,
      volumeRampSeconds: intValue(json['volumeRampSeconds'], 10).clamp(0, 60),
      armedAt: parseNextTimestamp(json['armedAt']),
      challengeKind: ChallengeKind.values.firstWhere(
        (kind) => kind.name == json['challengeKind'],
        orElse: () => ChallengeKind.math,
      ),
      difficulty: ChallengeDifficulty.values.firstWhere(
        (level) => level.name == json['difficulty'],
        orElse: () => ChallengeDifficulty.medium,
      ),
      // Pre-0.3 alarms keep the level their owner chose until explicitly opted in.
      escalateOnSnooze: json['escalateOnSnooze'] == true,
      // Relocation is an explicit choice; older alarms retain a fixed button.
      moveSnoozeButton: json['moveSnoozeButton'] == true,
      nextAt: parseNextTimestamp(json['nextAt']),
    );
  }
}

List<String> get shortWeekdays => [
  appStrings.shortMonday,
  appStrings.shortTuesday,
  appStrings.shortWednesday,
  appStrings.shortThursday,
  appStrings.shortFriday,
  appStrings.shortSaturday,
  appStrings.shortSunday,
];

String alarmRepeatLabel(Alarm alarm) {
  if (alarm.weekdays.isEmpty) return appStrings.once;
  if (alarm.weekdays.length == 7) return appStrings.everyDay;
  if (Alarm._sameDays(alarm.weekdays, const [1, 2, 3, 4, 5])) {
    return appStrings.weekdays;
  }
  if (Alarm._sameDays(alarm.weekdays, const [6, 7])) return appStrings.weekends;
  final days = [...alarm.weekdays]..sort();
  return days.map((day) => shortWeekdays[day - 1]).join(', ');
}

class AlarmEvent {
  const AlarmEvent({
    this.exitKind,
    required this.eventId,
    required this.alarmId,
    required this.occurrenceId,
    required this.type,
    required this.at,
    this.snoozesUsed = 0,
    this.snoozedMinutes = 0,
    this.nextAt,
    this.configurationId = '',
  });
  // Native delivery metadata only. Deliberately excluded from history/sync JSON.
  // Cleanup finishes before acknowledgement; replay still carries this token.
  final String configurationId;
  final String? exitKind;
  final String eventId;
  final String alarmId;
  final String occurrenceId;
  final String type;
  final DateTime at;
  final int snoozesUsed;
  final int snoozedMinutes;
  final DateTime? nextAt;

  factory AlarmEvent.fromJson(Map<String, dynamic> json) => AlarmEvent(
    configurationId: json['configurationId'] as String? ?? '',
    eventId: json['eventId'] as String,
    exitKind: json['exitKind'] as String?,
    alarmId: json['id'] as String? ?? '',
    occurrenceId: json['occurrenceId'] as String? ?? '',
    type: json['type'] as String? ?? 'unknown',
    at: parseTimestamp(json['at']) ?? DateTime.fromMillisecondsSinceEpoch(0),
    snoozesUsed: intValue(json['snoozesUsed'], 0),
    snoozedMinutes: intValue(json['snoozedMinutes'], 0),
    nextAt: parseNextTimestamp(json['nextAt']),
  );
  Map<String, Object?> toJson() => {
    'eventId': eventId,
    'id': alarmId,
    'occurrenceId': occurrenceId,
    'type': type,
    'at': at.millisecondsSinceEpoch,
    'snoozesUsed': snoozesUsed,
    'snoozedMinutes': snoozedMinutes,
    if (nextAt != null) 'nextAt': nextAt!.millisecondsSinceEpoch,
  };

  String get label => switch (type) {
    'armed' => appStrings.alarmSet,
    'fired' || 'ringing' => appStrings.alarmRang,
    'snoozed' => appStrings.snoozeLabel(snoozesUsed),
    'dismissed' => appStrings.alarmDismissed,
    'emergency_dismissed' || 'emergency' => appStrings.emergencyDismissal,
    'timed_out' => appStrings.stoppedAfter15Minutes,
    'cancelled' => appStrings.alarmCanceled,
    'missed' => appStrings.alarmMissed,
    'schedule_failed' => appStrings.couldntScheduleTheNextAlarm,
    _ => appStrings.alarmEvent,
  };
}

class RingingAlarm {
  const RingingAlarm({
    required this.alarm,
    required this.occurrenceId,
    required this.firedAt,
    required this.snoozesUsed,
    this.snoozedMinutes,
    this.quietUsed = 0,
    this.quietRemainingSeconds = 0,
    this.waitingAlarms = 0,
    this.snoozedUntil,
  });
  final int quietUsed;
  final int quietRemainingSeconds;
  final int waitingAlarms;
  final DateTime? snoozedUntil;
  bool get isSnoozed => snoozedUntil != null;
  final Alarm alarm;
  final String occurrenceId;
  final DateTime firedAt;
  final int snoozesUsed;
  final int? snoozedMinutes;
  int get minutesRemaining =>
      (alarm.snoozeBudget -
              (snoozedMinutes ?? snoozesUsed * alarm.snoozeMinutes))
          .clamp(0, 300);
  int get defaultSnoozeMinutes =>
      alarm.snoozeMinutes.clamp(1, minutesRemaining.clamp(1, 30));
  // Compatibility for consumers which only need to know whether snooze is available.
  int get snoozesRemaining => (minutesRemaining / alarm.snoozeMinutes).ceil();
  ChallengeDifficulty get challengeDifficulty =>
      alarm.difficultyForSnoozes(snoozesUsed);

  factory RingingAlarm.fromJson(Map<String, dynamic> json) {
    final nested = json['alarm'];
    final config = nested is Map ? Map<String, dynamic>.from(nested) : json;
    return RingingAlarm(
      alarm: Alarm.fromJson(config),
      occurrenceId: json['occurrenceId'] as String? ?? config['id'] as String,
      firedAt: parseTimestamp(json['firedAt']) ?? DateTime.now(),
      quietUsed: intValue(json['quietUsed'], 0),
      quietRemainingSeconds: intValue(json['quietRemainingSeconds'], 0),
      waitingAlarms: intValue(json['waitingAlarms'], 0),
      snoozedUntil: json['state'] == 'snoozed'
          ? parseNextTimestamp(json['nextAt'])
          : null,
      snoozesUsed: intValue(json['snoozesUsed'], 0),
      snoozedMinutes: json['snoozedMinutes'] is num
          ? intValue(json['snoozedMinutes'], 0)
          : null,
    );
  }
}

bool validBackgroundName(Object? value) =>
    value is String &&
    RegExp(
      r'^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}\.jpg$',
    ).hasMatch(value);
