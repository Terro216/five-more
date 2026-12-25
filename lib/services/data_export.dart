import 'dart:convert';

import 'package:flutter/services.dart';

import '../models/alarm.dart';
import 'local_database.dart';
import 'sync_service.dart';

class ExportInterrupted implements Exception {}

class DataExport {
  DataExport(this.db, this.sync, {required this.canContinue});
  final LocalDatabase db;
  final SyncService sync;
  final bool Function() canContinue;
  static const _channel = MethodChannel('five_more/export');

  static String csvCell(Object? value) {
    var text = value?.toString() ?? '';
    // A quoted spreadsheet cell can still be evaluated as a formula.
    if (value is String && RegExp(r'^\s*[=+\-@\t\r\n]').hasMatch(text)) {
      text = "'$text";
    }
    return '"${text.replaceAll('"', '""')}"';
  }

  static Map<String, Object?> alarmFields(Alarm a) => {
    'id': a.id,
    'title': a.title,
    'hour': a.hour,
    'minute': a.minute,
    'weekdays': a.weekdays,
    'enabled': a.enabled,
    'dismissalMode': a.dismissalMode,
    'challengeKind': a.challengeKind.name,
    'difficulty': a.difficulty.name,
    'mixOrder': a.mixOrder.map((k) => k.name).toList(),
    'snoozeMinutes': a.snoozeMinutes,
    'snoozeBudgetMinutes': a.snoozeBudget,
    'moveSnoozeButton': a.moveSnoozeButton,
    'escalateOnSnooze': a.escalateOnSnooze,
    'vibration': a.vibration,
    'volumeRampSeconds': a.volumeRampSeconds,
    'sound': a.sound.startsWith('file:') ? 'custom' : a.sound,
    'deleteAfterDismiss': a.deleteAfterDismiss,
    'oneShotAt': a.oneShotAt?.millisecondsSinceEpoch,
  };

  static const _columns = {
    'event': [
      'eventId',
      'id',
      'occurrenceId',
      'type',
      'at',
      'snoozesUsed',
      'snoozedMinutes',
      'nextAt',
    ],
    'sleep': [
      'occurrenceId',
      'wokeAt',
      'bedAt',
      'sleepQuality',
      'wakeQuality',
      'bedSource',
      'wakeSource',
      'separate',
      'occurrences',
    ],
    'journal': ['occurrenceId', 'comment', 'skipped', 'estimate', 'timeZone'],
    'note': ['file', 'at', 'seconds'],
  };

  void _check() {
    if (!canContinue()) throw ExportInterrupted();
  }

  Future<void> _olderEvents() async {
    final session = sync.sessionId;
    final account = sync.accountId;
    final origin = sync.endpoint;
    int? at;
    String? id;
    final from = DateTime.fromMillisecondsSinceEpoch(0);
    final until = DateTime.fromMillisecondsSinceEpoch(4133980800001);
    void checkAccount() {
      _check();
      if (!sync.enabled ||
          !sync.signedIn ||
          sync.accountId != account ||
          session != sync.sessionId ||
          sync.endpoint != origin) {
        throw ExportInterrupted();
      }
    }

    sync.invalidateHistoryCache();
    while (true) {
      checkAccount();
      final response = await sync.history(
        from,
        until,
        beforeAt: at,
        beforeId: id,
      );
      checkAccount();
      final page = (response['records'] as List)
          .map((r) => Map<String, dynamic>.from(r as Map))
          .toList();
      if (page.any((r) => r['kind'] != 'event')) throw const FormatException();
      await db.receivePage(page, fromHistory: true);
      if (response['more'] != true) return;
      if (page.isEmpty || (page.last['at'] == at && page.last['id'] == id)) {
        throw const FormatException();
      }
      at = page.last['at'] as int;
      id = page.last['id'] as String;
    }
  }

  Future<void> _append(String file, String text) async {
    _check();
    await _channel.invokeMethod<void>('append', {
      'file': file,
      'bytes': utf8.encode(text),
    });
  }

  /// null means the system picker was cancelled. Otherwise return the number
  /// of voice notes unavailable locally, explicitly listed in the manifest.
  Future<int?> save({
    required bool journal,
    required bool audio,
    required bool cloud,
    Map<String, Object?>? preferences,
  }) async {
    _check();
    if (cloud) await _olderEvents();
    _check();
    final created = DateTime.now().toUtc();
    final counts = <String, int>{};
    final notes = <String>[];
    await _channel.invokeMethod<void>('begin');
    try {
      if (preferences != null) {
        await _append('settings.json', jsonEncode(preferences));
      }
      // One consistent read across pages. No network, UI or audio I/O in this transaction.
      await (await db.database).transaction((txn) async {
        for (final kind in [
          'event',
          'sleep',
          if (journal) 'journal',
          if (audio) 'note',
        ]) {
          final columns = _columns[kind]!;
          await _append('$kind.csv', '\ufeff${columns.join(',')}\r\n');
          await _append('$kind.json', '[');
          int? at;
          String? id;
          var count = 0;
          while (true) {
            _check();
            final rows = await db.exportPage(
              kind,
              executor: txn,
              beforeAt: at,
              beforeId: id,
            );
            if (rows.isEmpty) break;
            final csv = StringBuffer(), json = StringBuffer();
            for (final r in rows) {
              final data =
                  jsonDecode(r['data'] as String) as Map<String, dynamic>;
              if (kind == 'event' &&
                  (data['id'] as String).startsWith('preview:')) {
                continue;
              }
              final safe = {
                for (final k in columns)
                  if (data.containsKey(k)) k: data[k],
              };
              if (kind == 'note') notes.add(data['file'] as String);
              if (count++ > 0) json.write(',');
              json.write(jsonEncode(safe));
              csv.write(
                columns
                    .map((k) {
                      final v = data[k];
                      return csvCell(v is Map || v is List ? jsonEncode(v) : v);
                    })
                    .join(','),
              );
              csv.write('\r\n');
            }
            await _append('$kind.csv', csv.toString());
            await _append('$kind.json', json.toString());
            at = rows.last['at'] as int;
            id = rows.last['id'] as String;
          }
          await _append('$kind.json', ']');
          counts[kind] = count;
        }
      });
      _check();
      return await _channel.invokeMethod<int>('save', {
        'manifest': jsonEncode({
          'format': 'five-more',
          'version': 1,
          'createdUtc': created.toIso8601String(),
          'timeUnit': 'Unix milliseconds UTC',
          'counts': counts,
          'olderServerEventsRequested': cloud,
          'settings': preferences != null,
          'voiceFilesRequested': audio,
        }),
        'audio': notes,
      });
    } finally {
      try {
        await _channel.invokeMethod<void>('end');
      } catch (_) {}
    }
  }
}
