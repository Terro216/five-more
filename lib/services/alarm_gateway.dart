import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../l10n/strings.dart';
import '../models/alarm.dart';
import '../models/device_alarm_check.dart';

class AlarmDeviceStatus {
  const AlarmDeviceStatus({
    this.platform = 'preview',
    this.supported = false,
    this.exactAlarms = false,
    this.notifications = false,
    this.fullScreenIntent = false,
    this.challengeEnforced = true,
    this.scheduledCount = 0,
    this.scheduledIds,
    this.error,
    this.alarms = const [],
    this.batteryOptimized,
    this.alarmVolume,
    this.alarmMaxVolume,
    this.activeTest,
    this.deviceAdminActive,
    this.powerMenuGuardActive,
    this.bootRecoverySupported,
    this.recoveryError,
  });

  final String platform;
  final bool supported;
  final bool exactAlarms;
  final bool notifications;
  final bool fullScreenIntent;
  final bool challengeEnforced;
  final int scheduledCount;
  // Null for legacy/test gateways without a registration snapshot. An empty
  // snapshot is authoritative, even if local preferences still say enabled.
  final Set<String>? scheduledIds;
  final String? error;
  final List<Alarm> alarms;
  final bool? batteryOptimized;
  final int? alarmVolume;
  final int? alarmMaxVolume;
  final DeviceAlarmCheck? activeTest;
  final bool? deviceAdminActive;
  final bool? powerMenuGuardActive;
  final bool? bootRecoverySupported;
  final String? recoveryError;
  bool get canSchedule => supported && exactAlarms && notifications;
  bool get unavailable => !supported && error != null;
  bool get needsAttention =>
      supported &&
      (!exactAlarms ||
          !notifications ||
          !fullScreenIntent ||
          alarmVolume == 0 ||
          error != null ||
          recoveryError != null);

  factory AlarmDeviceStatus.fromJson(Map<String, dynamic> json) =>
      AlarmDeviceStatus(
        platform: json['platform'] as String? ?? 'preview',
        supported: json['supported'] == true,
        exactAlarms: json['exactAlarms'] == true,
        notifications: json['notifications'] == true,
        fullScreenIntent: json['fullScreenIntent'] == true,
        challengeEnforced: json['challengeEnforced'] != false,
        scheduledCount: intValue(json['scheduledCount'], 0),
        scheduledIds: {
          for (final item
              in (json['alarms'] as List? ?? const []).whereType<Map>())
            if (item['id'] is String &&
                item['enabled'] == true &&
                item['scheduled'] != false &&
                !(item['id'] as String).startsWith('preview:'))
              item['id'] as String,
        },
        activeTest: DeviceAlarmCheck.tryFromJson(json['activeTest']),
        deviceAdminActive: json['deviceAdminActive'] is bool
            ? json['deviceAdminActive'] as bool
            : null,
        powerMenuGuardActive: json['powerMenuGuardActive'] is bool
            ? json['powerMenuGuardActive'] as bool
            : null,
        bootRecoverySupported: json['bootRecoverySupported'] is bool
            ? json['bootRecoverySupported'] as bool
            : null,
        recoveryError: alarmErrorMessage(json['recoveryError'] as String?),
        batteryOptimized: json['batteryOptimized'] is bool
            ? json['batteryOptimized'] as bool
            : null,
        alarmVolume: json['alarmVolume'] is num
            ? (json['alarmVolume'] as num).toInt()
            : null,
        alarmMaxVolume: json['alarmMaxVolume'] is num
            ? (json['alarmMaxVolume'] as num).toInt()
            : null,
        error: alarmErrorMessage(json['error'] as String?),
        alarms: (json['alarms'] as List? ?? const [])
            .whereType<Map>()
            .map((item) => Alarm.fromJson(Map<String, dynamic>.from(item)))
            .where((alarm) => !alarm.id.startsWith('preview:'))
            .toList(),
      );
}

String? alarmErrorMessage(String? error) => switch (error) {
  'exact_alarm_permission' => appStrings.allowExactAlarmsInYourPhoneSettings,
  'alarm_active' => appStrings.dismissBeforeScheduleChange,
  'snooze_limit' => appStrings.noSnoozeTimeLeftMessage,
  'quiet_unavailable' => appStrings.quietUnavailable,
  'not_found' => appStrings.alarmNotFoundHint,
  'not_ringing' => appStrings.thisAlarmIsNoLongerRinging,
  'test_alarm_active' => appStrings.finishOrCancelTheCurrentAlarmTest,
  'invalid_test_id' => appStrings.thisActionCanOnlyCancelATest,
  'invalid_test_delay' => appStrings.couldntScheduleTheTestAlarmTryAgain,
  'invalid_challenge' => appStrings.challengeSettingsSaveError,
  'unsupported_permission' => appStrings.thisSettingIsUnavailableOnThisDevice,
  'settings_unavailable' => appStrings.openSystemSettingError,
  'invalid_id' ||
  'invalid_hour' ||
  'invalid_minute' ||
  'invalid_schedule' => appStrings.checkTheTimeRepeatDaysAndSnooze,
  'sound_unavailable' => appStrings.soundUnavailable,
  'schedule_failed' => appStrings.schedulePermissionError,
  'nfc_unsupported' => appStrings.nfcUnsupported,
  'nfc_disabled' => appStrings.nfcDisabled,
  'alarm_audio_error' => appStrings.alarmAudioError,
  'alarm_history_pending' => appStrings.alarmHistoryPending,
  'emergency_state_not_saved' => appStrings.emergencyStateSaveError,
  _ => error,
};

class AlarmResult {
  const AlarmResult({
    required this.ok,
    this.error,
    this.nextAt,
    this.alarm,
    this.snoozesUsed,
  });
  final bool ok;
  final String? error;
  final DateTime? nextAt;
  final Alarm? alarm;
  final int? snoozesUsed;

  factory AlarmResult.fromJson(Map<String, dynamic> json) => AlarmResult(
    ok: json['ok'] == true,
    error: alarmErrorMessage(json['error'] as String?),
    nextAt: parseNextTimestamp(json['nextAt']),
    alarm: json['alarm'] is Map
        ? Alarm.fromJson(Map<String, dynamic>.from(json['alarm'] as Map))
        : null,
    snoozesUsed: json['snoozesUsed'] is num
        ? (json['snoozesUsed'] as num).toInt()
        : null,
  );
}

abstract class AlarmGateway {
  Future<AlarmDeviceStatus> status();
  Future<void> requestPermissions({String? target});
  Future<AlarmResult> restoreAlarms();
  Future<AlarmResult> schedule(Alarm alarm);
  Future<AlarmResult> cancel(String id, {bool remove = false});
  Future<AlarmResult> quiet(String id, String occurrenceId, int generation);
  Future<AlarmResult> snooze(
    String id, {
    required String occurrenceId,
    required int generation,
    int? minutes,
  });
  Future<AlarmResult> dismiss(
    String id, {
    bool emergency = false,
    String? occurrenceId,
    int? generation,
  });
  Future<AlarmResult> testAlarm(String id, {int delaySeconds = 20});
  Future<AlarmResult> cancelTestAlarm(String id);
  Future<RingingAlarm?> getRingingAlarm();
  Future<List<RingingAlarm>> getSnoozedAlarms();
  Future<List<AlarmEvent>> drainEvents();
  Future<void> ackEvents(List<String> eventIds);
}

class NativeAlarmGateway implements AlarmGateway {
  static const _channel = MethodChannel('five_more/alarm');

  Future<Map<String, dynamic>> _map(
    String method, [
    Map<String, Object?>? args,
  ]) async {
    final result = await _channel.invokeMethod<Object?>(method, args);
    if (result is! Map) {
      throw const FormatException('Invalid native alarm response');
    }
    return Map<String, dynamic>.from(result);
  }

  @override
  Future<AlarmDeviceStatus> status() async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      return const AlarmDeviceStatus();
    }
    try {
      final status = AlarmDeviceStatus.fromJson(await _map('status'));
      if (status.supported) return status;
    } catch (_) {
      // Missing or malformed mobile replies must never enter web draft mode.
    }
    return AlarmDeviceStatus(
      platform: defaultTargetPlatform.name,
      error: appStrings.systemAlarmUnavailable,
    );
  }

  @override
  Future<void> requestPermissions({String? target}) async {
    final result = await _map('requestPermissions', {'target': ?target});
    if (result['ok'] == false) {
      throw PlatformException(
        code: 'permission_settings',
        message: alarmErrorMessage(result['error'] as String?),
      );
    }
  }

  Future<AlarmResult> _action(String method, Map<String, Object?> args) async {
    try {
      return AlarmResult.fromJson(await _map(method, args));
    } on MissingPluginException {
      return AlarmResult(
        ok: false,
        error: appStrings.onlyPracticeIsAvailableOnThisPlatform,
      );
    } on PlatformException catch (error) {
      return AlarmResult(ok: false, error: error.message ?? error.code);
    }
  }

  @override
  Future<AlarmResult> quiet(String id, String occurrenceId, int generation) =>
      _action('quiet', {
        'id': id,
        'occurrenceId': occurrenceId,
        'generation': generation,
      });
  @override
  Future<AlarmResult> schedule(Alarm alarm) =>
      _action('schedule', alarm.toJson()..remove('nextAt'));
  @override
  Future<AlarmResult> restoreAlarms() => _action('restoreAlarms', {});
  @override
  Future<AlarmResult> cancel(String id, {bool remove = false}) =>
      _action('cancel', {'id': id, if (remove) 'remove': true});
  @override
  Future<AlarmResult> snooze(
    String id, {
    required String occurrenceId,
    required int generation,
    int? minutes,
  }) => _action('snooze', {
    'id': id,
    'occurrenceId': occurrenceId,
    'generation': generation,
    'minutes': ?minutes,
  });
  @override
  Future<AlarmResult> dismiss(
    String id, {
    bool emergency = false,
    String? occurrenceId,
    int? generation,
  }) => _action('dismiss', {
    'id': id,
    'emergency': emergency,
    'occurrenceId': ?occurrenceId,
    'generation': ?generation,
  });
  @override
  Future<AlarmResult> testAlarm(String id, {int delaySeconds = 20}) =>
      _action('testAlarm', {'id': id, 'delaySeconds': delaySeconds});

  @override
  Future<AlarmResult> cancelTestAlarm(String id) =>
      _action('cancelTestAlarm', {'id': id});

  @override
  Future<RingingAlarm?> getRingingAlarm() async {
    final result = await _channel.invokeMethod<Object?>('getRingingAlarm');
    if (result == null) return null;
    if (result is! Map || result['ok'] == false) {
      throw const FormatException('Invalid active alarm response');
    }
    final map = Map<String, dynamic>.from(result);
    if (map['state'] == 'snoozed' || map['state'] == 'dismissed') return null;
    return RingingAlarm.fromJson(map);
  }

  @override
  Future<List<RingingAlarm>> getSnoozedAlarms() async {
    final result = await _channel.invokeMethod<Object?>('getSnoozedAlarms');
    if (result is! List) throw const FormatException('Invalid snooze response');
    return result
        .whereType<Map>()
        .map((raw) => RingingAlarm.fromJson(Map<String, dynamic>.from(raw)))
        .where((alarm) => alarm.isSnoozed)
        .toList();
  }

  @override
  Future<List<AlarmEvent>> drainEvents() async {
    final result = await _channel.invokeMethod<Object?>('drainEvents');
    if (result is! List) return [];
    return result
        .whereType<Map>()
        .map((event) => AlarmEvent.fromJson(Map<String, dynamic>.from(event)))
        .toList();
  }

  @override
  Future<void> ackEvents(List<String> eventIds) async {
    await _channel.invokeMethod<Object?>('ackEvents', {'eventIds': eventIds});
  }
}
