import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../l10n/strings.dart';
import '../models/alarm.dart';
import '../models/device_alarm_check.dart';
import '../services/alarm_gateway.dart';
import '../services/alarm_storage.dart';

class AlarmController extends ChangeNotifier {
  AlarmController({
    required this.gateway,
    required this.storage,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;
  final AlarmGateway gateway;
  final AlarmStorage storage;
  final DateTime Function() _now;
  DateTime get now => _now();
  DeviceAlarmCheck? deviceCheck;

  List<Alarm> _alarms = [];
  List<AlarmEvent> _events = [];
  List<AlarmEvent> sleepEvents = [];
  Future<void> _refreshSleepEvents() async {
    sleepEvents = await storage.eventsBetween(
      now.subtract(const Duration(hours: 54)),
      now.add(const Duration(seconds: 1)),
    );
  }

  List<Alarm> get alarms => List.unmodifiable(_alarms);
  List<AlarmEvent> get events => List.unmodifiable(_events.reversed);
  AlarmDeviceStatus device = const AlarmDeviceStatus();
  Set<String>? _registered;
  bool get _native => device.supported || device.unavailable;

  Future<void> _readStatus() async {
    try {
      device = await gateway.status();
    } catch (_) {
      device = AlarmDeviceStatus(
        platform: device.platform,
        error: appStrings.systemAlarmUnavailable,
      );
    }
    _registered = device.scheduledIds?.toSet();
    if (device.unavailable) {
      error = device.error;
    } else if (error == appStrings.systemAlarmUnavailable) {
      error = null;
    }
  }

  // Keep the user's choice for recovery. Show a two-state switch driven by
  // registration, never by a locally extrapolated future occurrence.
  bool isScheduled(Alarm alarm) {
    if (!alarm.enabled) return false;
    if (ringing?.alarm.id == alarm.id) return true;
    return device.supported &&
        device.exactAlarms &&
        (_registered?.contains(alarm.id) ?? true);
  }

  String? scheduleError(Alarm alarm) {
    if (!alarm.enabled || isScheduled(alarm)) return null;
    if (device.unavailable) return device.error;
    if (!device.supported) return null;
    if (!device.exactAlarms) {
      return appStrings.allowExactAlarmsInYourPhoneSettings;
    }
    return appStrings.scheduleUnconfirmed;
  }

  RingingAlarm? ringing;
  List<RingingAlarm> snoozedAlarms = [];
  RingingAlarm? activeOccurrence(String id) => ringing?.alarm.id == id
      ? ringing
      : snoozedAlarms.where((active) => active.alarm.id == id).firstOrNull;
  bool loading = true;
  bool nativeStateKnown = false;
  bool busy = false;
  final Set<String> _pendingAlarmIds = {};
  bool isAlarmBusy(String id) => _pendingAlarmIds.contains(id);
  Alarm? alarmById(String id) => _alarms.where((a) => a.id == id).firstOrNull;
  Future<AlarmResult> _forAlarm(
    String id,
    Future<AlarmResult> Function() action,
  ) async {
    if (!_pendingAlarmIds.add(id)) {
      return AlarmResult(
        ok: false,
        error: appStrings.waitForThisAlarmToFinishUpdating,
      );
    }
    _notify();
    try {
      return await action();
    } finally {
      _pendingAlarmIds.remove(id);
      _notify();
    }
  }

  bool storageHealthy = true;
  String? error;
  bool _disposed = false;
  bool _pollPending = false;
  Future<void> _queue = Future.value();
  Timer? _timer;

  Future<void> initialize({bool startPolling = true}) => _enqueue(() async {
    await _readStatus();
    // Let the alarm UI appear before loading SQLite history or the diary.
    if (_native) {
      try {
        ringing = await gateway.getRingingAlarm();
        if (ringing != null) _notify();
      } catch (_) {
        error ??= appStrings.systemAlarmCheckError;
      }
    }
    try {
      final snapshot = await storage.load();
      _alarms = [...snapshot.alarms];
      _events = [...snapshot.events];
      deviceCheck = snapshot.deviceCheck;
      await _refreshSleepEvents();
    } catch (_) {
      storageHealthy = false;
      error = appStrings.savedSettingsReadError;
    }
    try {
      await _recoverNativeCheck();
      if (_native) {
        await _refreshNative();
        if (storageHealthy) await _mergeNativeConfigs();
      }
    } catch (_) {
      error ??= appStrings.systemAlarmCheckError;
    }
    loading = false;
    _notify();
    if (startPolling && !_disposed && _foreground) {
      _timer?.cancel();
      _timer = Timer.periodic(const Duration(seconds: 1), (_) => poll());
    }
  });

  bool _foreground = true;
  void setForeground(bool foreground) {
    _foreground = foreground;
    _timer?.cancel();
    _timer = null;
    if (!foreground) {
      nativeStateKnown = false;
      _notify();
    }
    if (foreground && !_disposed) {
      // FiveMoreApp already refreshes once before resuming network work.
      _timer = Timer.periodic(const Duration(seconds: 1), (_) => poll());
    }
  }

  Future<T> _enqueue<T>(Future<T> Function() action, {bool mutation = false}) {
    final completer = Completer<T>();
    _queue = _queue.then((_) async {
      if (mutation) {
        busy = true;
        error = null;
        _notify();
      }
      try {
        completer.complete(await action());
      } catch (exception, stack) {
        completer.completeError(exception, stack);
      } finally {
        if (mutation) {
          busy = false;
          _notify();
        }
      }
    });
    return completer.future;
  }

  Future<AlarmResult> _mutate(
    Future<AlarmResult> Function() action, {
    bool requiresStorage = true,
  }) => _enqueue(() async {
    if (!storageHealthy && requiresStorage) {
      return AlarmResult(
        ok: false,
        error: error ?? appStrings.storageIsUnavailable,
      );
    }
    try {
      final result = await action();
      if (!result.ok) error = result.error ?? appStrings.couldntUpdateTheAlarm;
      return result;
    } catch (_) {
      error = appStrings.alarmActionFailed;
      return AlarmResult(ok: false, error: error);
    }
  }, mutation: true);

  bool _savePending = false;
  Future<void> _persist() async {
    await storage.save(
      AlarmSnapshot(alarms: _alarms, events: _events, deviceCheck: deviceCheck),
    );
    if (_savePending && error == appStrings.alarmStateSavePending) error = null;
    _savePending = false;
  }

  // A local write failure must not turn a successful native operation into
  // a request to repeat that operation. Retry only the local snapshot.
  Future<void> _saveAfterMutation() async {
    try {
      await _persist();
    } catch (_) {
      if (!device.supported) rethrow;
      _savePending = true;
      error = appStrings.alarmStateSavePending;
    }
  }

  Future<void> _recoverNativeCheck() async {
    final native = device.activeTest;
    if (native == null ||
        native.previewAlarmId == deviceCheck?.previewAlarmId) {
      return;
    }
    // Native scheduling may survive process death before Dart saved its record.
    // Recover only an unconfirmed check, never an inferred successful delivery.
    deviceCheck = native;
    if (!storageHealthy) return;
    try {
      await _persist();
    } catch (_) {
      error = appStrings.restoredTestNotSaved;
    }
  }

  Future<AlarmResult> saveAlarm(
    Alarm alarm, {
    bool allowPreviewDraft = true,
    Alarm? original,
    bool preserveEnabled = false,
  }) => _forAlarm(
    alarm.id,
    () => _saveAlarm(
      alarm,
      allowPreviewDraft: allowPreviewDraft,
      original: original,
      preserveEnabled: preserveEnabled,
    ),
  );

  // A repeat may advance while the editor is open. Compare all other fields,
  // including enabled and the configuration ID (empty on legacy alarms).
  String _editorVersion(Alarm alarm) =>
      jsonEncode(alarm.toJson()..remove('nextAt'));

  Future<AlarmResult> _saveAlarm(
    Alarm alarm, {
    bool allowPreviewDraft = true,
    bool? enabledOverride,
    Alarm? original,
    bool preserveEnabled = false,
  }) => _mutate(() async {
    if (device.unavailable) return AlarmResult(ok: false, error: device.error);
    // Check inside the mutation queue, after any preceding dismissal or
    // refresh. An old editor must never recreate a deleted one-shot alarm.
    if (original != null) {
      final current = alarmById(alarm.id);
      if (current == null) {
        return AlarmResult(
          ok: false,
          error: appStrings.thisAlarmHasAlreadyBeenDeleted,
        );
      }
      if (_editorVersion(current) != _editorVersion(original)) {
        return AlarmResult(
          ok: false,
          error: appStrings.alarmChangedWhileEditing,
        );
      }
      if (preserveEnabled) {
        final issue = scheduleError(current);
        if (issue != null) return AlarmResult(ok: false, error: issue);
        alarm = alarm.copyWith(enabled: current.enabled);
      }
    }
    final savedAt = now;
    if (enabledOverride != null) {
      final current = alarmById(alarm.id);
      if (current == null) {
        return AlarmResult(
          ok: false,
          error: appStrings.thisAlarmHasAlreadyBeenDeleted,
        );
      }
      alarm = current.copyWith(enabled: enabledOverride);
      final deadline = current.oneShotAt;
      if (enabledOverride && deadline != null && !deadline.isAfter(savedAt)) {
        final origin = current.armedAt;
        // The editor and the controller can record the start a few ms apart.
        final minutes = origin == null
            ? 0
            : (deadline.difference(origin).inMilliseconds /
                      Duration.millisecondsPerMinute)
                  .round();
        if (minutes < 1 || minutes > 1440) {
          return AlarmResult(
            ok: false,
            error: appStrings.checkTheTimeRepeatDaysAndSnooze,
          );
        }
        final next = savedAt.add(Duration(minutes: minutes));
        alarm = alarm.copyWith(
          hour: next.hour,
          minute: next.minute,
          oneShotAt: next,
        );
      }
    }
    alarm = alarm.copyWith(configurationId: newAlarmId());
    if (alarm.enabled) alarm = alarm.copyWith(armedAt: savedAt);
    Alarm saved;
    if (!device.supported) {
      if (!allowPreviewDraft) {
        return AlarmResult(
          ok: false,
          error: appStrings.youreInPreviewModeSystemAlarmsAre,
        );
      }
      saved = alarm.copyWith(enabled: false, clearNextAt: true);
    } else {
      final result = await gateway.schedule(alarm);
      if (!result.ok || (alarm.enabled && result.nextAt == null)) {
        // The native rollback itself may have failed. Recheck registration
        // before continuing to display the former time.
        await _readStatus();
        return result.ok
            ? AlarmResult(ok: false, error: appStrings.scheduleUnconfirmed)
            : result;
      }
      saved = alarm.copyWith(
        nextAt: result.nextAt,
        clearNextAt: !alarm.enabled || result.nextAt == null,
      );
      if (saved.enabled) {
        _registered?.add(saved.id);
      } else {
        _registered?.remove(saved.id);
      }
    }
    final index = _alarms.indexWhere((item) => item.id == saved.id);
    if (index < 0) {
      _alarms.add(saved);
    } else {
      _alarms[index] = saved;
    }
    if (saved.enabled && !saved.id.startsWith('preview:')) {
      final id = newAlarmId();
      _events.add(
        AlarmEvent(
          eventId: id,
          alarmId: saved.id,
          occurrenceId: 'setup:$id',
          type: 'armed',
          at: now,
          nextAt: saved.nextAt,
        ),
      );
    }
    await _saveAfterMutation();
    return AlarmResult(ok: true, alarm: saved, nextAt: saved.nextAt);
  });

  Future<AlarmResult> setEnabled(Alarm alarm, bool enabled) => _forAlarm(
    alarm.id,
    () => _saveAlarm(alarm, enabledOverride: enabled, allowPreviewDraft: false),
  );

  Future<AlarmResult> deleteAlarm(String id) => _forAlarm(
    id,
    () => _mutate(() async {
      if (device.unavailable) {
        return AlarmResult(ok: false, error: device.error);
      }
      if (device.supported) {
        final result = await gateway.cancel(id, remove: true);
        if (!result.ok) return result;
        _registered?.remove(id);
      }
      _alarms.removeWhere((alarm) => alarm.id == id);
      await _saveAfterMutation();
      return const AlarmResult(ok: true);
    }),
  );

  Future<AlarmResult> quiet(RingingAlarm source) => _mutate(() async {
    final current = await gateway.getRingingAlarm();
    if (current == null ||
        current.occurrenceId != source.occurrenceId ||
        current.snoozesUsed != source.snoozesUsed) {
      return AlarmResult(
        ok: false,
        error: appStrings.thisAlarmHasAlreadyStoppedRinging,
      );
    }
    final result = await gateway.quiet(
      source.alarm.id,
      source.occurrenceId,
      source.snoozesUsed,
    );
    ringing = await gateway.getRingingAlarm();
    return result;
  }, requiresStorage: false);

  Future<AlarmResult> snooze({
    String? alarmId,
    String? occurrenceId,
    int? generation,
    int? minutes,
  }) {
    // Capture the originating screen before queueing: a native timeout may
    // expose another overlapping alarm while this action is waiting its turn.
    final expectedAlarmId = alarmId ?? ringing?.alarm.id;
    final expectedOccurrenceId = occurrenceId ?? ringing?.occurrenceId;
    final expectedGeneration = generation ?? ringing?.snoozesUsed;
    return _mutate(() async {
      final active = ringing;
      if (active == null ||
          active.alarm.id != expectedAlarmId ||
          active.occurrenceId != expectedOccurrenceId ||
          active.snoozesUsed != expectedGeneration) {
        return AlarmResult(ok: false, error: appStrings.alarmEndedCheckCurrent);
      }
      if (active.minutesRemaining <= 0) {
        return AlarmResult(ok: false, error: appStrings.noSnoozeTimeLeft);
      }
      if (minutes != null &&
          (minutes < 1 || minutes > active.minutesRemaining || minutes > 30)) {
        return AlarmResult(
          ok: false,
          error: appStrings.chooseASnoozeWithinYourRemainingTime,
        );
      }
      final result = await gateway.snooze(
        active.alarm.id,
        occurrenceId: active.occurrenceId,
        generation: active.snoozesUsed,
        minutes: minutes ?? active.defaultSnoozeMinutes,
      );
      if (result.ok) {
        ringing = null;
        try {
          await _refreshNative();
        } catch (_) {
          nativeStateKnown = false;
          error = appStrings.systemAlarmStatusError;
        }
      }
      return result;
    }, requiresStorage: false);
  }

  Future<AlarmResult> dismiss({
    bool emergency = false,
    bool disableAlarm = false,
    String? alarmId,
    String? occurrenceId,
    int? generation,
  }) {
    final expectedAlarmId = alarmId ?? ringing?.alarm.id;
    final expectedOccurrenceId = occurrenceId ?? ringing?.occurrenceId;
    return _mutate(() async {
      final active = expectedAlarmId == null
          ? null
          : activeOccurrence(expectedAlarmId);
      if (active == null ||
          active.alarm.id != expectedAlarmId ||
          active.occurrenceId != expectedOccurrenceId ||
          (generation != null && active.snoozesUsed != generation)) {
        return AlarmResult(ok: false, error: appStrings.alarmEndedCheckCurrent);
      }
      final result = await gateway.dismiss(
        active.alarm.id,
        emergency: emergency,
        occurrenceId: active.occurrenceId,
        generation: active.snoozesUsed,
      );
      if (result.ok) {
        if (ringing?.occurrenceId == active.occurrenceId) ringing = null;
        snoozedAlarms.removeWhere((a) => a.occurrenceId == active.occurrenceId);
        AlarmResult? disabled;
        if (disableAlarm) {
          try {
            disabled = await gateway.cancel(active.alarm.id);
          } catch (_) {
            disabled = const AlarmResult(ok: false);
          }
        }
        try {
          await _refreshNative();
          await _readStatus();
          if (storageHealthy) await _mergeNativeConfigs();
        } catch (_) {
          error = appStrings.dismissedRefreshPending;
        }
        if (disabled != null && !disabled.ok) {
          return AlarmResult(
            ok: false,
            error: appStrings.alarmDismissedScheduleError(
              disabled.error ?? appStrings.checkTheSchedule,
            ),
          );
        }
      }
      return result;
    }, requiresStorage: false);
  }

  Future<AlarmResult> testAlarm(String id) => startDeviceCheck(id);

  Future<AlarmResult> startDeviceCheck(
    String sourceAlarmId, {
    int delaySeconds = 20,
  }) => _mutate(() async {
    if (delaySeconds < 1 || delaySeconds > 60) {
      return AlarmResult(
        ok: false,
        error: appStrings.chooseBetween1And60Seconds,
      );
    }
    if (deviceCheck?.pending == true) {
      return AlarmResult(
        ok: false,
        error: appStrings.finishOrCancelTheCurrentAlarmTest,
      );
    }
    await _readStatus();
    await _recoverNativeCheck();
    if (deviceCheck?.pending == true) {
      return AlarmResult(ok: false, error: appStrings.testAlarmAlreadyPending);
    }
    if (!device.supported) {
      return AlarmResult(
        ok: false,
        error: appStrings.phoneRequiredForAlarmTest,
      );
    }
    if (!device.canSchedule) {
      return AlarmResult(
        ok: false,
        error: appStrings.allowNotificationsAndExactAlarmsFirst,
      );
    }
    if (sourceAlarmId.startsWith('preview:') ||
        !_alarms.any((alarm) => alarm.id == sourceAlarmId)) {
      return AlarmResult(
        ok: false,
        error: appStrings.saveAnAlarmBeforeTestingIt,
      );
    }
    ringing = await gateway.getRingingAlarm();
    nativeStateKnown = true;
    if (ringing != null) {
      return AlarmResult(
        ok: false,
        error: appStrings.dismissTheCurrentAlarmFirst,
      );
    }
    final startedAt = now;
    final result = await gateway.testAlarm(
      sourceAlarmId,
      delaySeconds: delaySeconds,
    );
    if (!result.ok) return result;
    final previewId = result.alarm?.id;
    final dueAt = result.nextAt;
    if (previewId == null ||
        !previewId.startsWith('preview:') ||
        dueAt == null ||
        dueAt.isBefore(startedAt)) {
      if (previewId?.startsWith('preview:') == true) {
        await gateway.cancelTestAlarm(previewId!);
      }
      return AlarmResult(
        ok: false,
        error: appStrings.yourPhoneDidntConfirmTheTestTime,
      );
    }
    final previous = deviceCheck;
    deviceCheck = DeviceAlarmCheck(
      sourceAlarmId: sourceAlarmId,
      previewAlarmId: previewId,
      startedAt: startedAt,
      dueAt: dueAt,
    );
    try {
      await _persist();
    } catch (_) {
      var cancelled = false;
      try {
        cancelled = (await gateway.cancelTestAlarm(previewId)).ok;
      } catch (_) {
        // Keep the current preview's identity available for the emergency path.
      }
      if (cancelled) deviceCheck = previous;
      return AlarmResult(
        ok: false,
        error: cancelled
            ? appStrings.testCanceledStorageError
            : appStrings.testCancellationUnconfirmed,
      );
    }
    return result;
  });

  Future<AlarmResult> finishDeviceCheck({
    required bool heard,
    String? previewAlarmId,
  }) {
    final expectedId = previewAlarmId ?? deviceCheck?.previewAlarmId;
    return _mutate(() async {
      final check = deviceCheck;
      if (check == null ||
          !check.pending ||
          check.previewAlarmId != expectedId) {
        return AlarmResult(
          ok: false,
          error: appStrings.thisTestHasAlreadyEndedOrBeen,
        );
      }
      if (!check.canConfirm(now)) {
        return AlarmResult(
          ok: false,
          error: appStrings.waitForTheTestAlarmToRing,
        );
      }
      // Also cancels a late or snoozed preview. Never resolve the real schedule.
      final cancelled = await gateway.cancelTestAlarm(check.previewAlarmId);
      if (!cancelled.ok) return cancelled;
      final confirmed = check.confirmed(heard: heard, at: now);
      await storage.save(
        AlarmSnapshot(alarms: _alarms, events: _events, deviceCheck: confirmed),
      );
      deviceCheck = confirmed;
      ringing = await gateway.getRingingAlarm();
      nativeStateKnown = true;
      return const AlarmResult(ok: true);
    });
  }

  Future<AlarmResult> cancelDeviceCheck({String? previewAlarmId}) {
    final expectedId = previewAlarmId ?? deviceCheck?.previewAlarmId;
    return _mutate(() async {
      final check = deviceCheck;
      if (check == null ||
          !check.pending ||
          check.previewAlarmId != expectedId) {
        return AlarmResult(
          ok: false,
          error: appStrings.thisTestHasAlreadyEndedOrBeen,
        );
      }
      final result = await gateway.cancelTestAlarm(check.previewAlarmId);
      if (!result.ok) return result;
      // Silence/cancellation succeeds even when saving the UI record does not.
      deviceCheck = null;
      ringing = await gateway.getRingingAlarm();
      nativeStateKnown = true;
      if (!storageHealthy) {
        return AlarmResult(
          ok: false,
          error: appStrings.testCanceledStorageUnavailable,
        );
      }
      try {
        await _persist();
      } catch (_) {
        return AlarmResult(
          ok: false,
          error: appStrings.testCancellationSaveError,
        );
      }
      return result;
    }, requiresStorage: false);
  }

  Future<void> requestPermissions({String? target}) => _enqueue(() async {
    try {
      await gateway.requestPermissions(target: target);
      await _readStatus();
      await _recoverNativeCheck();
      if (storageHealthy) await _mergeNativeConfigs();
      error = device.unavailable ? device.error : null;
    } catch (_) {
      error = appStrings.openPermissionsError;
    }
    _notify();
  });

  Future<AlarmResult> restoreAlarms() => _mutate(() async {
    if (!device.supported || device.bootRecoverySupported != true) {
      return AlarmResult(
        ok: false,
        error: appStrings.scheduleRecoveryIsUnavailableHere,
      );
    }
    final result = await gateway.restoreAlarms();
    await _readStatus();
    if (storageHealthy) await _mergeNativeConfigs();
    if (result.ok &&
        (!device.supported ||
            device.error != null ||
            device.recoveryError != null)) {
      return AlarmResult(
        ok: false,
        error:
            device.recoveryError ??
            device.error ??
            appStrings.scheduleRestoreUnconfirmed,
      );
    }
    return result;
  }, requiresStorage: false);

  Future<void> refreshStatus() => _enqueue(() async {
    try {
      await _readStatus();
      await _recoverNativeCheck();
      if (_native) {
        await _refreshNative();
        if (storageHealthy) await _mergeNativeConfigs();
      }
    } catch (_) {
      error = appStrings.systemAlarmStatusError;
    }
    _notify();
  });

  Future<void> poll() async {
    if (_disposed || loading || _pollPending || !_native) return;
    _pollPending = true;
    try {
      await _enqueue(() async {
        final before = _ringState();
        final previousSnoozes = snoozedAlarms.map(_snoozeState).toList();
        final previousError = error;
        final wasUnavailable = device.unavailable;
        if (wasUnavailable) await _readStatus();
        final hadEvents = await _refreshNative();
        if (wasUnavailable && device.supported && storageHealthy) {
          await _recoverNativeCheck();
          await _mergeNativeConfigs();
        }
        if (_savePending && storageHealthy && !hadEvents) {
          await _saveAfterMutation();
        }
        if (hadEvents ||
            wasUnavailable != device.unavailable ||
            previousError != error ||
            before != _ringState() ||
            !listEquals(
              previousSnoozes,
              snoozedAlarms.map(_snoozeState).toList(),
            )) {
          _notify();
        }
      });
    } catch (_) {
      nativeStateKnown = false;
      error = appStrings.systemAlarmUnavailable;
      _notify();
    } finally {
      _pollPending = false;
    }
  }

  // Compare only the mutable fields of a live occurrence. Its configuration
  // is locked until dismissal. Idle polls never serialize the archive.
  Record _ringState() => (
    nativeStateKnown,
    ringing?.occurrenceId,
    ringing?.snoozesUsed,
    ringing?.quietUsed,
    ringing?.quietRemainingSeconds,
    ringing?.waitingAlarms,
  );

  Record _snoozeState(RingingAlarm value) => (
    value.alarm.id,
    value.occurrenceId,
    value.snoozesUsed,
    value.snoozedUntil,
  );

  Future<bool> _refreshNative() async {
    // A verified ring must suspend optional work before reading the archive.
    final previous = _ringState();
    ringing = await gateway.getRingingAlarm();
    if (ringing != null && previous != _ringState()) _notify();
    snoozedAlarms = await gateway.getSnoozedAlarms();
    nativeStateKnown = _foreground;
    if (!storageHealthy) return false;
    // Native keeps pending entries until local storage succeeds. Replays after
    // process death or a failed acknowledgement are deduplicated by event ID.
    final incoming = await gateway.drainEvents();
    if (incoming.isNotEmpty) {
      final known = _events.map((event) => event.eventId).toSet();
      for (final event in incoming) {
        if (event.alarmId.startsWith('preview:')) continue;
        if (!known.add(event.eventId)) {
          // A synced copy can precede its local native replay. Preserve the
          // local-only outcome without applying the state transition twice.
          if (event.exitKind != null) {
            final index = _events.indexWhere((e) => e.eventId == event.eventId);
            if (index >= 0 && _events[index].exitKind == null) {
              _events[index] = event;
            }
          }
          continue;
        }
        _events.add(event);
        final index = _alarms.indexWhere((alarm) => alarm.id == event.alarmId);
        if (index < 0) continue;
        final alarm = _alarms[index];
        if (alarm.configurationId.isNotEmpty &&
            alarm.configurationId != event.configurationId) {
          continue;
        }
        final finished = const [
          'dismissed',
          'emergency_dismissed',
          'emergency',
          'timed_out',
          'cancelled',
        ].contains(event.type);
        if (event.type == 'schedule_failed') {
          _registered?.remove(alarm.id);
          error = appStrings.scheduleUnconfirmed;
        } else if (finished && alarm.weekdays.isEmpty) {
          _alarms[index] = alarm.copyWith(enabled: false, clearNextAt: true);
        } else if (event.nextAt != null) {
          _alarms[index] = alarm.copyWith(nextAt: event.nextAt);
        } else if (finished ||
            event.type == 'fired' ||
            event.type == 'ringing') {
          if (_registered != null) {
            _registered?.remove(alarm.id);
          } else if (alarm.weekdays.isNotEmpty) {
            _alarms[index] = alarm.copyWith(
              nextAt: alarm.nextOccurrence(event.at),
            );
          }
        }
      }
      _events.sort((a, b) => a.at.compareTo(b.at));
      try {
        await _persist();
        // First commit history, then remove only the exact configuration that
        // produced a final dismissal. Replays run this even for known events.
        final beforeCleanup = [..._alarms];
        _alarms.removeWhere(
          (alarm) =>
              alarm.weekdays.isEmpty &&
              alarm.deleteAfterDismiss &&
              alarm.configurationId.isNotEmpty &&
              incoming.any(
                (event) =>
                    !event.alarmId.startsWith('preview:') &&
                    event.alarmId == alarm.id &&
                    event.configurationId == alarm.configurationId &&
                    const [
                      'dismissed',
                      'emergency_dismissed',
                      'emergency',
                    ].contains(event.type),
              ),
        );
        if (_alarms.length != beforeCleanup.length) {
          try {
            await _persist();
          } catch (_) {
            _alarms = beforeCleanup;
            rethrow;
          }
        }
        await gateway.ackEvents(
          incoming.map((event) => event.eventId).toList(),
        );
        await _readStatus();
        await _mergeNativeConfigs();
        await _refreshSleepEvents();
      } catch (_) {
        error = appStrings.historySavePending;
      }
    }
    return incoming.isNotEmpty;
  }

  Future<void> _mergeNativeConfigs() async {
    if (device.alarms.isEmpty) return;
    var changed = false;
    for (final native in device.alarms) {
      if (native.id.startsWith('preview:')) continue;
      final index = _alarms.indexWhere((alarm) => alarm.id == native.id);
      if (index < 0) {
        // cancel retains a disabled native record. Do not resurrect a draft
        // that the user intentionally deleted from the application.
        if (!native.enabled) continue;
        _alarms.add(native);
        changed = true;
      } else if (_alarms[index].toJson().toString() !=
          native.toJson().toString()) {
        _alarms[index] = native;
        changed = true;
      }
    }
    if (changed) await _persist();
  }

  Alarm? nextAlarm(DateTime now) {
    Alarm? nearest;
    DateTime? earliest;
    for (final alarm in _alarms) {
      if (!isScheduled(alarm) || ringing?.alarm.id == alarm.id) continue;
      final date = nextTime(alarm, now);
      if (!date.isAfter(now)) continue;
      if (earliest == null || date.isBefore(earliest)) {
        nearest = alarm;
        earliest = date;
      }
    }
    return nearest;
  }

  DateTime nextTime(Alarm alarm, DateTime now) =>
      activeOccurrence(alarm.id)?.snoozedUntil ??
      alarm.nextAt ??
      (_registered == null ? alarm.nextOccurrence(now) : now);

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}
