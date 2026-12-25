import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/strings.dart';
import '../models/alarm.dart';
import '../models/device_alarm_check.dart';
import 'local_database.dart';

class AlarmSnapshot {
  const AlarmSnapshot({
    this.alarms = const [],
    this.events = const [],
    this.deviceCheck,
  });
  final List<Alarm> alarms;
  final List<AlarmEvent> events;
  final DeviceAlarmCheck? deviceCheck;
}

abstract class AlarmStorage {
  Future<AlarmSnapshot> load();
  Future<void> save(AlarmSnapshot snapshot);
  Future<List<AlarmEvent>> eventsBetween(DateTime from, DateTime until);
}

class LocalAlarmStorage implements AlarmStorage {
  static const _key = 'five_more.state.v1';
  Map<String, String?> _storedEvents = {};

  @override
  Future<List<AlarmEvent>> eventsBetween(DateTime from, DateTime until) async {
    if (usesSqlite) {
      return (await LocalDatabase.instance.records(
        'event',
        from: from,
        until: until,
      )).map(AlarmEvent.fromJson).toList();
    }
    return (await load()).events
        .where((e) => !e.at.isBefore(from) && e.at.isBefore(until))
        .toList();
  }

  @override
  Future<AlarmSnapshot> load() async {
    if (usesSqlite) {
      final db = LocalDatabase.instance;
      final state = await db.setting('alarm_state') ?? {};
      final events = (await db.records(
        'event',
        limit: 500,
      )).reversed.map(AlarmEvent.fromJson).toList();
      _storedEvents = {for (final e in events) e.eventId: e.exitKind};
      return AlarmSnapshot(
        alarms: (state['alarms'] as List? ?? [])
            .map((e) => Alarm.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList(),
        events: events,
        deviceCheck: DeviceAlarmCheck.tryFromJson(state['deviceCheck']),
      );
    }
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return const AlarmSnapshot();
    final json = jsonDecode(raw) as Map<String, dynamic>;
    return AlarmSnapshot(
      deviceCheck: DeviceAlarmCheck.tryFromJson(json['deviceCheck']),
      alarms: (json['alarms'] as List? ?? [])
          .whereType<Map>()
          .map((item) => Alarm.fromJson(Map<String, dynamic>.from(item)))
          .toList(),
      events: (json['events'] as List? ?? [])
          .whereType<Map>()
          .map((item) => AlarmEvent.fromJson(Map<String, dynamic>.from(item)))
          .toList(),
    );
  }

  @override
  Future<void> save(AlarmSnapshot snapshot) async {
    if (usesSqlite) {
      // Only a successful transaction advances the known IDs. On failure
      // include the whole unsaved delta in the next attempt, before native ack.
      final ids = {for (final e in snapshot.events) e.eventId: e.exitKind};
      final pending = snapshot.events
          .where(
            (e) =>
                !_storedEvents.containsKey(e.eventId) ||
                (e.exitKind != null && _storedEvents[e.eventId] == null),
          )
          .map((e) => {...e.toJson(), 'exitKind': ?e.exitKind})
          .toList();
      await LocalDatabase.instance.saveAlarmState({
        'alarms': snapshot.alarms.map((a) => a.toJson()).toList(),
        'deviceCheck': snapshot.deviceCheck?.toJson(),
      }, pending);
      _storedEvents = ids;
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setString(
      _key,
      jsonEncode({
        'version': 2,
        'alarms': snapshot.alarms.map((alarm) => alarm.toJson()).toList(),
        'events': snapshot.events.map((event) => event.toJson()).toList(),
        'deviceCheck': snapshot.deviceCheck?.toJson(),
      }),
    );
    if (!saved) {
      throw StateError(appStrings.couldntSaveSettingsOnThisDevice);
    }
  }
}
