import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../models/alarm.dart';
import '../models/morning_stats.dart';
import '../models/sleep_entry.dart';

/// Snapshot at form open, independent of later sync refreshes.
typedef SleepReviewBase = ({Map<String, dynamic>? entry, String? comment});

class SleepReviewConflict implements Exception {
  const SleepReviewConflict();
}

/// App history lives here. Native alarm state stays in its Direct Boot store.
class LocalDatabase {
  LocalDatabase({this.path});
  static LocalDatabase instance = LocalDatabase();
  final String? path;
  // Only committed history changes invalidate the in-memory archive cache.
  int _historyRevision = 0;
  int get historyRevision => _historyRevision;
  int _remoteJournalRevision = 0;
  int get remoteJournalRevision => _remoteJournalRevision;
  int _remoteNoteRevision = 0;
  int get remoteNoteRevision => _remoteNoteRevision;
  Future<Database>? _opening;
  Future<Database> get database => _opening ??= _open();

  Future<Database> _open() async {
    final db = await openDatabase(
      path ?? '${await getDatabasesPath()}/five_more.db',
      version: 1,
      onConfigure: (db) async {
        await db.execute('PRAGMA foreign_keys = ON');
      },
      onCreate: (db, version) async {
        await db.execute(
          'CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        );
        await db.execute(
          'CREATE TABLE records (kind TEXT NOT NULL, id TEXT NOT NULL, data TEXT NOT NULL, at INTEGER NOT NULL, revision INTEGER NOT NULL DEFAULT 0, dirty INTEGER NOT NULL DEFAULT 1, deleted INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(kind,id))',
        );
        await db.execute(
          'CREATE INDEX records_time ON records(kind,at DESC,id)',
        );
        await db.execute('CREATE INDEX records_pending ON records(dirty,kind)');
      },
    );
    try {
      // Local-only provenance. Do not extend the immutable event payload sent
      // to existing servers, even when re-reading this database for export.
      await db.execute(
        'CREATE TABLE IF NOT EXISTS local_event_details (id TEXT PRIMARY KEY, exitKind TEXT NOT NULL)',
      );
      await db.execute(
        'CREATE TABLE IF NOT EXISTS detached_occurrences (id TEXT PRIMARY KEY)',
      );
      await db.execute(
        'CREATE INDEX IF NOT EXISTS records_archive ON records(kind,deleted,at DESC,id DESC)',
      );
      final migrated = await db.query(
        'settings',
        where: 'key = ?',
        whereArgs: ['legacy_migrated'],
      );
      if (migrated.isEmpty) {
        final prefs = await SharedPreferences.getInstance();
        // Parse everything before beginning. Corrupt legacy data must not be
        // replaced with an empty database or acknowledged as migrated.
        final alarmRaw = prefs.getString('five_more.state.v1');
        final sleepRaw = prefs.getString('five_more.sleep.v1');
        final alarms = alarmRaw == null
            ? <String, dynamic>{}
            : jsonDecode(alarmRaw) as Map<String, dynamic>;
        final sleep = sleepRaw == null
            ? <String, dynamic>{}
            : jsonDecode(sleepRaw) as Map<String, dynamic>;
        await db.transaction((txn) async {
          await txn.insert('settings', {
            'key': 'alarm_state',
            'value': jsonEncode({...alarms, 'events': []}),
          });
          await txn.insert('settings', {
            'key': 'journal',
            'value': jsonEncode({...sleep, 'entries': [], 'notes': []}),
          });
          for (final raw in (alarms['events'] as List? ?? [])) {
            final row = Map<String, dynamic>.from(raw as Map);
            if ((row['id'] as String? ?? '').startsWith('preview:')) continue;
            await _put(
              txn,
              'event',
              row['eventId'] as String,
              row,
              row['at'] as int,
            );
          }
          for (final raw in (sleep['entries'] as List? ?? [])) {
            final row = Map<String, dynamic>.from(raw as Map);
            await _put(
              txn,
              'sleep',
              row['occurrenceId'] as String,
              row,
              row['wokeAt'] as int,
            );
          }
          for (final raw in (sleep['notes'] as List? ?? [])) {
            final row = Map<String, dynamic>.from(raw as Map);
            await _put(
              txn,
              'note',
              row['file'] as String,
              row,
              row['at'] as int,
            );
          }
          await txn.insert('settings', {
            'key': 'legacy_migrated',
            'value': 'true',
          });
        });
        // Keep the old snapshot for rollback; it is no longer the live store.
      }
      await _migrateJournalDetails(db);
      return db;
    } catch (_) {
      await db.close();
      _opening = null;
      rethrow;
    }
  }

  static Future<void> _migrateJournalDetails(Database db) =>
      db.transaction((txn) async {
        final rows = await txn.query(
          'settings',
          where: 'key = ?',
          whereArgs: ['journal'],
        );
        if (rows.isEmpty) return;
        final settings =
            jsonDecode(rows.single['value'] as String) as Map<String, dynamic>;
        const fields = {
          'comments': 'comment',
          'sleepEstimates': 'estimate',
          'sleepTimezones': 'timeZone',
        };
        if (!settings.containsKey('skipped') &&
            !fields.keys.any(settings.containsKey)) {
          return;
        }
        final details = <String, Map<String, dynamic>>{};
        for (final field in fields.entries) {
          final values = settings.remove(field.key) as Map? ?? {};
          for (final entry in values.entries) {
            (details[entry.key as String] ??= {})[field.value] = entry.value;
          }
        }
        for (final id
            in (settings.remove('skipped') as List? ?? []).cast<String>()) {
          (details[id] ??= {})['skipped'] = true;
        }
        for (final entry in details.entries) {
          final data = entry.value;
          await _writeJournalDetails(
            txn,
            entry.key,
            data,
            at:
                data['timeZone']?['wakeAt'] as int? ??
                data['estimate']?['wakeAt'] as int?,
          );
        }
        await txn.update(
          'settings',
          {'value': jsonEncode(settings)},
          where: 'key = ?',
          whereArgs: ['journal'],
        );
      });

  static Future<Map<String, dynamic>> _writeJournalDetails(
    DatabaseExecutor txn,
    String id,
    Map<String, dynamic> changes, {
    int? at,
  }) async {
    final existing = await txn.query(
      'records',
      columns: ['data'],
      where: "kind = 'journal' AND id = ?",
      whereArgs: [id],
    );
    final data = existing.isEmpty
        ? <String, dynamic>{'occurrenceId': id, 'at': 0}
        : jsonDecode(existing.single['data'] as String) as Map<String, dynamic>;
    if (at != null) data['at'] = at;
    for (final field in changes.entries) {
      if (field.key == 'estimate' && data.containsKey('estimate')) continue;
      if (field.value == null) {
        data.remove(field.key);
      } else {
        data[field.key] = field.value;
      }
    }
    await _put(txn, 'journal', id, data, data['at'] as int);
    return data;
  }

  Future<void> saveJournalDetails(
    Iterable<String> ids,
    Map<String, dynamic> changes,
  ) async {
    await (await database).transaction((txn) async {
      for (final id in ids) {
        await _writeJournalDetails(txn, id, changes);
      }
    });
  }

  Future<({Map<String, dynamic> entry, Map<String, dynamic> details})>
  saveSleepReview(
    Map<String, dynamic> entry,
    Map<String, dynamic> details, {
    SleepReviewBase? base,
  }) async {
    final id = entry['occurrenceId'] as String;
    final result = await (await database).transaction((txn) async {
      final next = {...entry}, updates = {...details};
      if (base != null) {
        final rows = await txn.query(
          'records',
          columns: ['kind', 'data', 'deleted'],
          where: "id = ? AND kind IN ('sleep','journal')",
          whereArgs: [id],
        );
        final live = <String, Map<String, dynamic>>{
          for (final row in rows)
            if (row['deleted'] == 0)
              row['kind'] as String:
                  jsonDecode(row['data'] as String) as Map<String, dynamic>,
        };
        final current = live['sleep'];
        final original = base.entry;
        if ((current == null) != (original == null) ||
            rows.any((row) => row['deleted'] == 1)) {
          throw const SleepReviewConflict();
        }
        // A form can be open while another device updates this very night.
        // Merge independent edits. Never apply old times to newer provenance.
        if (original != null && current != null) {
          final before = SleepEntry.fromJson(original).toJson();
          final fresh = SleepEntry.fromJson(current).toJson();
          for (final fields in const [
            ['sleepQuality'],
            ['wakeQuality'],
            ['bedAt', 'wokeAt', 'bedSource', 'wakeSource'],
            ['occurrences', 'separate'],
          ]) {
            bool same(Map<String, Object?> a, Map<String, Object?> b) =>
                fields.every((k) => jsonEncode(a[k]) == jsonEncode(b[k]));
            if (same(before, next)) {
              for (final field in fields) {
                next[field] = fresh[field];
              }
              if (fields.contains('bedAt')) updates.remove('timeZone');
            } else if (!same(before, fresh) && !same(next, fresh)) {
              throw const SleepReviewConflict();
            }
          }
        }
        if (updates.containsKey('comment')) {
          final currentComment = live['journal']?['comment'];
          if (updates['comment'] == base.comment) {
            updates.remove('comment');
          } else if (currentComment != base.comment &&
              updates['comment'] != currentComment) {
            throw const SleepReviewConflict();
          }
        }
      }
      final at = next['wokeAt'] as int;
      final changed = await _put(txn, 'sleep', id, next, at);
      final journal = await _writeJournalDetails(txn, id, {
        ...updates,
        'skipped': null,
      }, at: at);
      return (changed: changed, entry: next, details: journal);
    });
    if (result.changed) _historyRevision++;
    return (entry: result.entry, details: result.details);
  }

  Future<Map<String, dynamic>?> setting(String key) async {
    final rows = await (await database).query(
      'settings',
      where: 'key = ?',
      whereArgs: [key],
    );
    return rows.isEmpty
        ? null
        : jsonDecode(rows.first['value'] as String) as Map<String, dynamic>;
  }

  Future<void> setSetting(String key, Map<String, Object?> value) async =>
      (await database)
          .insert('settings', {
            'key': key,
            'value': jsonEncode(value),
          }, conflictAlgorithm: ConflictAlgorithm.replace)
          .then((_) {});

  /// Preserve the user's local archive on explicit account detachment. Later
  /// edits to the same nights must never be imported by another account.
  Future<void> detachHistory(DatabaseExecutor txn) async {
    final cut = DateTime.now().millisecondsSinceEpoch;
    await txn.insert('settings', {
      'key': 'detached_history',
      'value': jsonEncode({'at': cut}),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    String? beforeId;
    int? beforeAt;
    while (true) {
      final page = await exportPage(
        'event',
        executor: txn,
        beforeAt: beforeAt,
        beforeId: beforeId,
      );
      if (page.isEmpty) break;
      final batch = txn.batch();
      for (final row in page) {
        final event = jsonDecode(row['data'] as String) as Map;
        if (event['occurrenceId'] is String) {
          batch.insert('detached_occurrences', {
            'id': event['occurrenceId'],
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
      }
      await batch.commit(noResult: true);
      if (page.length < 250) break;
      beforeAt = page.last['at'] as int;
      beforeId = page.last['id'] as String;
    }
    await txn.update('records', {'revision': -1, 'dirty': 0});
  }

  static Future<int?> _detachedAt(DatabaseExecutor db) async {
    final rows = await db.query(
      'settings',
      columns: ['value'],
      where: "key = 'detached_history'",
    );
    if (rows.isEmpty) return null;
    return (jsonDecode(rows.single['value'] as String) as Map)['at'] as int;
  }

  static Future<bool> _detachedReview(
    DatabaseExecutor db,
    String id,
    Map<String, dynamic> value,
  ) async {
    final ids = {
      id,
      ...(value['occurrences'] as List? ?? const []).whereType<String>(),
    };
    return (await db.rawQuery(
      "SELECT 1 FROM records WHERE kind IN ('sleep','journal') AND id = ? AND revision < 0 "
      "UNION ALL SELECT 1 FROM detached_occurrences WHERE id IN (${List.filled(ids.length, '?').join(',')}) LIMIT 1",
      [id, ...ids],
    )).isNotEmpty;
  }

  static Future<bool> _put(
    DatabaseExecutor db,
    String kind,
    String id,
    Map<String, dynamic> value,
    int at,
  ) async {
    final data = jsonEncode(value);
    final old = await db.query(
      'records',
      where: 'kind = ? AND id = ?',
      whereArgs: [kind, id],
    );
    if (kind == 'event' && old.isNotEmpty) return false;
    if (old.isNotEmpty &&
        old.first['data'] == data &&
        old.first['deleted'] == 0) {
      return false;
    }
    if (old.isEmpty) {
      final detached = switch (kind) {
        'sleep' || 'journal' => await _detachedReview(db, id, value),
        'note' || 'event' => at <= (await _detachedAt(db) ?? -1),
        _ => false,
      };
      await db.insert('records', {
        'kind': kind,
        'id': id,
        'data': data,
        'at': at,
        if (detached) ...{'revision': -1, 'dirty': 0},
      });
    } else {
      await db.update(
        'records',
        {
          'data': data,
          'at': at,
          'dirty': (old.first['revision'] as int) < 0 ? 0 : 1,
          'deleted': 0,
        },
        where: 'kind = ? AND id = ?',
        whereArgs: [kind, id],
      );
    }
    return true;
  }

  Future<void> put(
    String kind,
    String id,
    Map<String, dynamic> value,
    int at,
  ) async {
    final changed = await (await database).transaction(
      (txn) => _put(txn, kind, id, value, at),
    );
    if (changed && (kind == 'event' || kind == 'sleep')) _historyRevision++;
  }

  Future<void> saveAlarmState(
    Map<String, Object?> state,
    Iterable<Map<String, Object?>> events,
  ) async {
    var changed = false;
    await (await database).transaction((txn) async {
      await txn.insert('settings', {
        'key': 'alarm_state',
        'value': jsonEncode(state),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      final pending = {
        for (final event in events)
          if (!(event['id'] as String).startsWith('preview:'))
            event['eventId'] as String: event,
      };
      final keys = pending.keys.toList();
      final cutoff = keys.isEmpty ? null : await _detachedAt(txn);
      // Stay below the bind limit on older devices, including large replays.
      for (var start = 0; start < keys.length; start += 500) {
        final page = keys.skip(start).take(500).toList();
        final existing = await txn.query(
          'records',
          columns: ['id'],
          where:
              "kind = 'event' AND id IN (${List.filled(page.length, '?').join(',')})",
          whereArgs: page,
        );
        final known = existing.map((r) => r['id']).toSet();
        final detached = cutoff == null
            ? <Object?>{}
            : (await txn.query(
                'detached_occurrences',
                columns: ['id'],
                where: "id IN (${List.filled(page.length, '?').join(',')})",
                whereArgs: [for (final k in page) pending[k]!['occurrenceId']],
              )).map((r) => r['id']).toSet();
        if (cutoff != null) {
          for (final id in page) {
            final event = pending[id]!;
            if ((event['at'] as int) <= cutoff) {
              detached.add(event['occurrenceId']);
            }
          }
        }
        final batch = txn.batch();
        for (final key in page) {
          final event = {...pending[key]!};
          final exit = event.remove('exitKind');
          if (!known.contains(key)) {
            final localOnly =
                cutoff != null &&
                ((event['at'] as int) <= cutoff ||
                    detached.contains(event['occurrenceId']));
            if (localOnly && event['occurrenceId'] is String) {
              batch.insert('detached_occurrences', {
                'id': event['occurrenceId'],
              }, conflictAlgorithm: ConflictAlgorithm.ignore);
            }
            batch.insert('records', {
              'kind': 'event',
              'id': key,
              'at': event['at'],
              'data': jsonEncode(event),
              if (localOnly) ...{'revision': -1, 'dirty': 0},
            });
            changed = true;
          }
          if (const ['normal', 'challenge', 'emergency'].contains(exit)) {
            batch.insert('local_event_details', {
              'id': key,
              'exitKind': exit,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
          }
        }
        await batch.commit(noResult: true);
      }
    });
    if (changed) _historyRevision++;
  }

  Future<List<Map<String, Object?>>> exportPage(
    String kind, {
    int? beforeAt,
    String? beforeId,
    DatabaseExecutor? executor,
  }) async {
    if (!const ['event', 'sleep', 'journal', 'note'].contains(kind)) {
      throw ArgumentError.value(kind, 'kind');
    }
    return (executor ?? await database).query(
      'records',
      columns: ['id', 'at', 'data'],
      where:
          'kind = ? AND deleted = 0${beforeAt == null ? '' : ' AND (at < ? OR (at = ? AND id < ?))'}',
      whereArgs: [
        kind,
        if (beforeAt != null) ...[beforeAt, beforeAt, beforeId!],
      ],
      orderBy: 'at DESC,id DESC',
      limit: 250,
    );
  }

  // Archive downloads must update local fallback charts without invalidating
  // the independent remote summary or restarting the pager.
  int _archiveRevision = 0;
  int get archiveRevision => _archiveRevision;

  Future<MorningStats?> morningStats(
    DateTime from,
    DateTime until, {
    required bool Function() active,
  }) async {
    final stats = MorningStatsBuilder(from: from, until: until);
    for (final contextOnly in [false, true]) {
      int? at;
      String? id;
      while (active() && (!contextOnly || stats.needsContext)) {
        final rows = await records(
          'event',
          from: contextOnly ? null : from,
          until: contextOnly ? from : until,
          beforeAt: at,
          beforeId: id,
          limit: 500,
        );
        if (!active()) return null;
        stats.add(rows.map(AlarmEvent.fromJson), contextOnly: contextOnly);
        if (rows.length < 500) break;
        id = rows.last['eventId'] as String;
        at = rows.last['at'] as int;
      }
    }
    return active() ? stats.finish() : null;
  }

  Future<List<Map<String, dynamic>>> records(
    String kind, {
    int? limit,
    int offset = 0,
    DateTime? from,
    DateTime? until,
    int? beforeAt,
    String? beforeId,
  }) async {
    final rows = await (await database).rawQuery(
      'SELECT r.data${kind == 'event' ? ', d.exitKind' : ''} FROM records r '
      '${kind == 'event' ? 'LEFT JOIN local_event_details d ON d.id = r.id ' : ''}'
      'WHERE r.kind = ? AND r.deleted = 0'
      '${from == null ? '' : ' AND r.at >= ?'}${until == null ? '' : ' AND r.at < ?'}'
      '${beforeAt == null ? '' : ' AND (r.at < ? OR (r.at = ? AND r.id < ?))'}'
      ' ORDER BY r.at DESC,r.id DESC LIMIT ? OFFSET ?',
      [
        kind,
        ?from?.millisecondsSinceEpoch,
        ?until?.millisecondsSinceEpoch,
        if (beforeAt != null) ...[beforeAt, beforeAt, beforeId!],
        limit ?? -1,
        offset,
      ],
    );
    return rows.map((row) {
      final data = jsonDecode(row['data'] as String) as Map<String, dynamic>;
      if (row['exitKind'] != null) data['exitKind'] = row['exitKind'];
      return data;
    }).toList();
  }

  Future<Map<String, dynamic>> sleepReviews() async {
    final rows = await (await database).query(
      'records',
      columns: ['kind', 'data'],
      where: "kind IN ('sleep','journal') AND deleted = 0",
      orderBy: 'at DESC, id DESC',
    );
    final sleep = <Map<String, dynamic>>[], details = <Map<String, dynamic>>[];
    for (final row in rows) {
      (row['kind'] == 'sleep' ? sleep : details).add(
        jsonDecode(row['data'] as String) as Map<String, dynamic>,
      );
    }
    Map<String, dynamic> values(String key) => {
      for (final row in details)
        if (row[key] != null) row['occurrenceId'] as String: row[key],
    };
    return {
      'entries': sleep,
      'comments': values('comment'),
      'sleepEstimates': values('estimate'),
      'sleepTimezones': values('timeZone'),
      'skipped': [
        for (final row in details)
          if (row['skipped'] == true) row['occurrenceId'],
      ],
    };
  }

  Future<Set<String>> deletedIds(String kind) async =>
      (await (await database).query(
        'records',
        columns: ['id'],
        where: 'kind = ? AND deleted = 1',
        whereArgs: [kind],
      )).map((row) => row['id'] as String).toSet();

  Future<bool> isDeleted(String kind, String id) async =>
      (await (await database).query(
        'records',
        columns: ['id'],
        where: 'kind = ? AND id = ? AND deleted = 1',
        whereArgs: [kind, id],
      )).isNotEmpty;
  Future<void> remove(String kind, String id) async {
    final changed = await (await database).update(
      'records',
      {'deleted': 1, 'dirty': 1},
      where: 'kind = ? AND id = ? AND deleted = 0',
      whereArgs: [kind, id],
    );
    if (changed > 0 && (kind == 'event' || kind == 'sleep')) _historyRevision++;
  }

  Future<List<Map<String, Object?>>> pending({
    bool audio = false,
    bool journal = false,
    int offset = 0,
  }) async => (await database).query(
    'records',
    where: "dirty = 1 AND revision >= 0 AND (kind IN ('event','sleep') OR (kind = 'journal' AND ?) OR (kind = 'note' AND (? OR (deleted = 1 AND revision > 0))))",
    whereArgs: [journal ? 1 : 0, audio ? 1 : 0],
    orderBy: 'at,id,kind',
    limit: 100,
    offset: offset,
  );

  /// Only acknowledge the exact payload sent. An edit during the HTTP request
  /// stays pending, but advances its base revision to the server's reply.
  Future<void> acknowledge(Map<String, Object?> sent, int revision) async {
    await (await database).rawUpdate(
      'UPDATE records SET revision = ?, dirty = CASE WHEN data = ? AND deleted = ? THEN 0 ELSE 1 END WHERE kind = ? AND id = ? AND revision >= 0',
      [revision, sent['data'], sent['deleted'], sent['kind'], sent['id']],
    );
  }

  static Map<String, Object?> _remoteRow(Map<String, dynamic> record) => {
    'kind': record['kind'],
    'id': record['id'],
    'data': jsonEncode(record['data']),
    'at': record['at'],
    'revision': record['revision'],
    'dirty': 0,
    'deleted': record['deleted'] == true ? 1 : 0,
  };

  void _receivedKinds(Set<String> kinds, bool fromHistory) {
    if (kinds.contains('note')) _remoteNoteRevision++;
    if (kinds.contains('sleep') || kinds.contains('journal')) {
      _remoteJournalRevision++;
    }
    if (fromHistory && kinds.contains('event')) _archiveRevision++;
    if (!fromHistory && (kinds.contains('event') || kinds.contains('sleep'))) {
      _historyRevision++;
    }
  }

  /// Never let a stale dialog override an edit made after the upload started.
  Future<bool> resolveConflict(
    Map<String, dynamic> remote,
    Map<String, Object?> local, {
    required bool keepLocal,
  }) async {
    final kind = remote['kind'] as String;
    if (local['dirty'] != 1 ||
        remote['id'] != local['id'] ||
        kind != local['kind']) {
      return false;
    }
    final count = await (await database).update(
      'records',
      keepLocal ? {'revision': remote['revision']} : _remoteRow(remote),
      where: 'kind = ? AND id = ? AND revision = ? AND data = ? AND deleted = ? AND dirty = 1',
      whereArgs: [
        kind,
        local['id'],
        local['revision'],
        local['data'],
        local['deleted'],
      ],
    );
    if (count != 0 && !keepLocal) _receivedKinds({kind}, false);
    return count == 1;
  }

  /// Returns true if the server confirmed a previously unacknowledged
  /// recording and its local deletion is now eligible for delivery.
  Future<bool> receivePage(
    Iterable<Map<String, dynamic>> records, {
    bool fromHistory = false,
  }) async {
    // Both bootstrap and incremental pulls can contain mixed record types.
    // Read each chunk in one query instead of a SELECT for every archived row.
    final grouped = <String, Map<String, Map<String, dynamic>>>{};
    for (final record in records) {
      final byId = grouped[record['kind'] as String] ??= {};
      final id = record['id'] as String;
      final prior = byId[id];
      if (prior == null ||
          (prior['revision'] as int) < (record['revision'] as int)) {
        byId[id] = record;
      }
    }
    if (grouped.isEmpty) return false;
    final changed = <String>{};
    var pendingDeletion = false;
    await (await database).transaction((txn) async {
      for (final group in grouped.entries) {
        final keys = group.value.keys.toList();
        for (var start = 0; start < keys.length; start += 250) {
          final ids = keys.skip(start).take(250).toList();
          final existing = await txn.query(
            'records',
            where:
                "kind = ? AND id IN (${List.filled(ids.length, '?').join(',')})",
            whereArgs: [group.key, ...ids],
          );
          final known = {for (final row in existing) row['id']: row};
          final writes = txn.batch();
          var write = false;
          for (final id in ids) {
            final record = group.value[id]!;
            final old = known[id];
            // A restore or a lost first POST receipt leaves the note at
            // revision zero. Learn its actual revision from the server,
            // without revealing the existence of recordings it never saw.
            if (group.key == 'note' &&
                old != null &&
                old['revision'] == 0 &&
                old['dirty'] == 1 &&
                (record['revision'] as int) > 0) {
              final local =
                  jsonDecode(old['data'] as String) as Map<String, dynamic>;
              final remote = record['data'] as Map<String, dynamic>;
              if (local['file'] == id &&
                  remote['file'] == id &&
                  (old['deleted'] == 1 ||
                      (record['deleted'] == false &&
                          mapEquals(local, remote)))) {
                final deleting =
                    old['deleted'] == 1 && record['deleted'] == false;
                writes.update(
                  'records',
                  {
                    'revision': record['revision'], 'dirty': deleting ? 1 : 0,
                    // A deletion needs only metadata the server already knows.
                    if (deleting) ...{
                      'data': jsonEncode(remote),
                      'at': record['at'],
                    },
                  },
                  where: "kind='note' AND id=?",
                  whereArgs: [id],
                );
                pendingDeletion |= deleting;
                write = true;
                continue;
              }
            }
            if (old != null &&
                (old['dirty'] == 1 ||
                    (old['revision'] as int) < 0 ||
                    (old['revision'] as int) >= (record['revision'] as int))) {
              continue;
            }
            final row = _remoteRow(record);
            if (old == null ||
                old['data'] != row['data'] ||
                old['at'] != row['at'] ||
                old['deleted'] != row['deleted']) {
              changed.add(group.key);
            }
            writes.insert(
              'records',
              row,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            write = true;
          }
          if (write) await writes.commit(noResult: true);
        }
      }
    });
    _receivedKinds(changed, fromHistory);
    return pendingDeletion;
  }

  Future<bool> receive(
    Map<String, dynamic> record, {
    bool fromHistory = false,
  }) async {
    var changed = false;
    final accepted = await (await database).transaction((txn) async {
      final old = await txn.query(
        'records',
        where: 'kind = ? AND id = ?',
        whereArgs: [record['kind'], record['id']],
      );
      if (old.isNotEmpty &&
          (old.first['dirty'] == 1 || (old.first['revision'] as int) < 0)) {
        return false;
      }
      if (old.isNotEmpty &&
          (old.first['revision'] as int) > (record['revision'] as int)) {
        return true;
      }
      final data = jsonEncode(record['data']);
      final deleted = record['deleted'] == true ? 1 : 0;
      changed =
          old.isEmpty ||
          old.first['data'] != data ||
          old.first['at'] != record['at'] ||
          old.first['deleted'] != deleted;
      if (changed || old.first['revision'] != record['revision']) {
        await txn.insert(
          'records',
          _remoteRow(record),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      return true;
    });
    if (changed) _receivedKinds({record['kind'] as String}, fromHistory);
    return accepted;
  }

  Future<void> close() async {
    final future = _opening;
    _opening = null;
    if (future != null) await (await future).close();
  }
}

bool get usesSqlite => !kIsWeb;
