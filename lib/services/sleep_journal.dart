import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/strings.dart';
import '../models/alarm.dart';
import '../models/sleep_entry.dart';
import '../models/sleep_session.dart';
import '../models/sleep_goals.dart';
import 'local_database.dart';
import 'native_extras.dart';

class SleepJournal extends ChangeNotifier {
  static const _key = 'five_more.sleep.v1';
  List<SleepEntry> entries = [];
  SleepGoals goals = const SleepGoals();
  Map<String, dynamic> sleepEstimates = {};
  Map<String, dynamic> comments = {};
  // Preserve the wall times recorded on the device where the night was rated.
  Map<String, dynamic> sleepTimezones = {};
  Future<void> setGoals(SleepGoals value) => _setSchedule(
    value,
    reminder,
    value.bedMinute ?? bedHour * 60 + bedMinute,
  );

  Future<void> saveEstimate(String id, Map<String, Object?> value) async {
    if (!ready) throw StateError(appStrings.sleepDiaryUnavailable);
    // Preserve the first proposal separately from later manual corrections.
    if (sleepEstimates.containsKey(id)) return;
    sleepEstimates[id] = value;
    try {
      if (usesSqlite) {
        await LocalDatabase.instance.saveJournalDetails(
          [id],
          {'estimate': value},
        );
        _notify();
      } else {
        await _persist();
      }
    } catch (_) {
      sleepEstimates.remove(id);
      rethrow;
    }
  }

  List<VoiceNote> notes = [];
  Set<String> skipped = {};
  bool reminder = false;
  int bedHour = 23;
  int bedMinute = 0;
  int fallingAsleepMinutes = 20;
  bool ready = false;
  String? _readError, _reminderError;
  String? get error => _readError ?? _reminderError;
  bool _disposed = false;
  int _remoteRevision = -1;
  int _remoteNoteRevision = -1;
  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> load() async {
    try {
      Map<String, dynamic>? data;
      if (usesSqlite) {
        final db = LocalDatabase.instance;
        await _readReviews();
        _remoteNoteRevision = db.remoteNoteRevision;
        data = {
          ...?await db.setting('journal'),
          'notes': await db.records('note'),
        };
      } else {
        final raw = (await SharedPreferences.getInstance()).getString(_key);
        if (raw != null) {
          data = jsonDecode(raw) as Map<String, dynamic>;
          _applyReviews(data);
        }
      }
      if (data != null) {
        goals = SleepGoals.fromJson(
          Map<String, dynamic>.from(data['goals'] as Map? ?? {}),
        );
        notes = (data['notes'] as List? ?? [])
            .map((e) => VoiceNote.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList();
        reminder = data['reminder'] == true;
        bedHour = (data['bedHour'] as int? ?? 23).clamp(0, 23);
        bedMinute = (data['bedMinute'] as int? ?? 0).clamp(0, 59);
        fallingAsleepMinutes = (data['fallingAsleepMinutes'] as int? ?? 20)
            .clamp(0, 120);
      }
      if (usesSqlite &&
          _remoteRevision != LocalDatabase.instance.remoteJournalRevision) {
        await _readReviews();
      }
      _readError = null;
      ready = true;
      if (NativeExtras.available) {
        try {
          final nativeNotes = await NativeExtras.call<List>('listNotes') ?? [];
          final known = {for (final n in notes) n.file: n};
          final deleted = usesSqlite
              ? await LocalDatabase.instance.deletedIds('note')
              : const <String>{};
          final recovered = <VoiceNote>[];
          for (final raw in nativeNotes.whereType<Map>()) {
            final note = VoiceNote.fromJson(Map<String, dynamic>.from(raw));
            if (deleted.contains(note.file)) continue;
            final previous = known.remove(note.file);
            recovered.add(previous ?? note);
            if (usesSqlite && previous == null) {
              await LocalDatabase.instance.put(
                'note',
                note.file,
                note.toJson(),
                note.at.millisecondsSinceEpoch,
              );
            }
          }
          // Remote notes may not have been downloaded to this device yet.
          notes = [...recovered, ...known.values];
          notes.sort((a, b) => a.at.compareTo(b.at));
          final state = await NativeExtras.call<Map>('bedtimeState');
          if (state != null) {
            _reminderError = state['error'] as String?;
            if (reminder &&
                state['enabled'] != true &&
                _reminderError == null) {
              _reminderError = appStrings.bedtimeNotScheduled;
            }
            reminder = state['enabled'] == true && _reminderError == null;
          }
        } catch (_) {
          if (reminder) {
            reminder = false;
            _reminderError = appStrings.bedtimeVerificationError;
          }
        }
      }
      // Older versions allowed two different bedtimes. Keep a scheduled
      // reminder at its actual time, otherwise prefer the explicit goal.
      final target = goals.bedMinute;
      if (target != null) {
        if (reminder) {
          goals = goals.withBedtime(bedHour * 60 + bedMinute);
        } else {
          bedHour = target ~/ 60;
          bedMinute = target % 60;
        }
      }
      if (usesSqlite &&
          _remoteNoteRevision != LocalDatabase.instance.remoteNoteRevision) {
        await _readNotes();
      }
    } catch (_) {
      _readError = appStrings.sleepDiaryReadError;
    }
    _notify();
  }

  void _applyReviews(Map<String, dynamic> data) {
    entries = (data['entries'] as List? ?? [])
        .map((e) => SleepEntry.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
    comments = Map<String, dynamic>.from(data['comments'] as Map? ?? {});
    sleepEstimates = Map<String, dynamic>.from(
      data['sleepEstimates'] as Map? ?? {},
    );
    sleepTimezones = Map<String, dynamic>.from(
      data['sleepTimezones'] as Map? ?? {},
    );
    skipped = (data['skipped'] as List? ?? []).whereType<String>().toSet();
  }

  Future<void> _readReviews() async {
    final db = LocalDatabase.instance;
    final revision = db.remoteJournalRevision;
    _applyReviews(await db.sleepReviews());
    _remoteRevision = revision;
  }

  Future<void> _readNotes() async {
    final db = LocalDatabase.instance;
    final revision = db.remoteNoteRevision;
    notes = (await db.records('note')).reversed
        .map(VoiceNote.fromJson)
        .toList();
    _remoteNoteRevision = revision;
  }

  Future<void> refreshSyncedReviews() async {
    if (!usesSqlite || !ready) return;
    final db = LocalDatabase.instance;
    final reviewsChanged = _remoteRevision != db.remoteJournalRevision;
    final notesChanged = _remoteNoteRevision != db.remoteNoteRevision;
    if (!reviewsChanged && !notesChanged) return;
    try {
      if (reviewsChanged) await _readReviews();
      if (notesChanged) await _readNotes();
    } catch (_) {
      _readError = appStrings.sleepDiaryReadError;
    }
    _notify();
  }

  Future<void> _persist() async {
    if (!ready) throw StateError(appStrings.sleepDiaryUnavailable);
    if (usesSqlite) {
      final db = LocalDatabase.instance;
      await db.setSetting('journal', {
        'reminder': reminder,
        'bedHour': bedHour,
        'bedMinute': bedMinute,
        'fallingAsleepMinutes': fallingAsleepMinutes,
        'goals': goals.toJson(),
      });
      _notify();
      return;
    }
    final ok = await (await SharedPreferences.getInstance()).setString(
      _key,
      jsonEncode({
        'entries': entries.map((e) => e.toJson()).toList(),
        'notes': notes.map((e) => e.toJson()).toList(),
        'skipped': skipped.toList(),
        'reminder': reminder,
        'bedHour': bedHour,
        'bedMinute': bedMinute,
        'fallingAsleepMinutes': fallingAsleepMinutes,
        'goals': goals.toJson(),
        'sleepEstimates': sleepEstimates,
        'comments': comments,
        'sleepTimezones': sleepTimezones,
      }),
    );
    if (!ok) throw StateError(appStrings.couldntSaveTheSleepDiary);
    _notify();
  }

  Future<void> saveEntry(
    SleepEntry entry, {
    String? comment,
    Map<String, Object?>? firstEstimate,
    SleepReviewBase? base,
  }) async {
    if (!ready) throw StateError(appStrings.sleepDiaryUnavailable);
    final id = entry.occurrenceId;
    final previousComment = comments[id];
    final trimmed = comment?.trim();
    final previousEntry = entries
        .where((e) => e.occurrenceId == entry.occurrenceId)
        .firstOrNull;
    final previousZone = sleepTimezones[entry.occurrenceId];
    final previousEstimate = sleepEstimates[entry.occurrenceId];
    final estimate = previousEstimate ?? firstEstimate;
    final latency = estimate is Map
        ? estimate['fallingAsleepMinutes'] as int?
        : null;
    final bedtime = SleepGoals.estimatedBedtime(entry.bedAt, latency ?? 0);
    final zone = {
      'bedAt': entry.bedAt.millisecondsSinceEpoch,
      'bedtimeAt': bedtime.millisecondsSinceEpoch,
      'wakeAt': entry.wokeAt.millisecondsSinceEpoch,
      'bedOffsetMinutes': previousEntry?.bedAt == entry.bedAt
          ? (previousZone is Map &&
                    previousZone['bedAt'] ==
                        entry.bedAt.millisecondsSinceEpoch &&
                    previousZone['bedtimeAt'] == bedtime.millisecondsSinceEpoch
                ? previousZone['bedOffsetMinutes']
                : null)
          : bedtime.toLocal().timeZoneOffset.inMinutes,
      'wakeOffsetMinutes': previousEntry?.wokeAt == entry.wokeAt
          ? (previousZone is Map &&
                    previousZone['wakeAt'] ==
                        entry.wokeAt.millisecondsSinceEpoch
                ? previousZone['wakeOffsetMinutes']
                : null)
          : entry.wokeAt.toLocal().timeZoneOffset.inMinutes,
    };
    final old = entries;
    final wasSkipped = skipped.contains(id);
    try {
      if (usesSqlite) {
        final saved = await LocalDatabase.instance.saveSleepReview(
          entry.toJson(),
          {
            'timeZone': zone,
            if (trimmed != null) 'comment': trimmed.isEmpty ? null : trimmed,
            'estimate': ?firstEstimate,
          },
          base: base,
        );
        if (base != null) {
          // Use the committed result, including concurrently updated fields.
          // Avoid re-reading every diary text after each individual edit.
          entries = [
            ...entries.where((e) => e.occurrenceId != id),
            SleepEntry.fromJson(saved.entry),
          ];
          void update(Map<String, dynamic> values, String key) {
            if (saved.details[key] == null) {
              values.remove(id);
            } else {
              values[id] = saved.details[key];
            }
          }

          update(comments, 'comment');
          update(sleepEstimates, 'estimate');
          update(sleepTimezones, 'timeZone');
          skipped.remove(id);
          _notify();
          return;
        }
      }
      skipped.remove(id);
      if (trimmed != null) {
        if (trimmed.isEmpty) {
          comments.remove(id);
        } else {
          comments[id] = trimmed;
        }
      }
      sleepTimezones[id] = zone;
      if (estimate != null) sleepEstimates[id] = estimate;
      entries = [
        ...entries.where((e) => e.occurrenceId != entry.occurrenceId),
        entry,
      ];
      if (usesSqlite) {
        _notify();
      } else {
        await _persist();
      }
    } catch (_) {
      if (usesSqlite) rethrow;
      entries = old;
      if (wasSkipped) skipped.add(id);
      if (previousEstimate == null) sleepEstimates.remove(id);
      if (previousComment == null) {
        comments.remove(id);
      } else {
        comments[id] = previousComment;
      }
      if (previousZone == null) {
        sleepTimezones.remove(entry.occurrenceId);
      } else {
        sleepTimezones[entry.occurrenceId] = previousZone;
      }
      rethrow;
    }
  }

  Future<void> skip(String occurrence) => skipAll([occurrence]);

  Future<void> skipAll(Iterable<String> occurrences) async {
    if (!ready) throw StateError(appStrings.sleepDiaryUnavailable);
    final old = Set<String>.from(skipped);
    final ids = occurrences.toSet();
    skipped.addAll(ids);
    try {
      if (usesSqlite) {
        await LocalDatabase.instance.saveJournalDetails(ids, {'skipped': true});
        _notify();
      } else {
        await _persist();
      }
    } catch (_) {
      skipped = old;
      rethrow;
    }
  }

  Future<void> addNote(VoiceNote note) async {
    if (!ready) throw StateError(appStrings.sleepDiaryUnavailable);
    if (usesSqlite) {
      await LocalDatabase.instance.put(
        'note',
        note.file,
        note.toJson(),
        note.at.millisecondsSinceEpoch,
      );
    }
    notes = [...notes, note];
    try {
      await _persist();
    } catch (_) {
      notes.remove(note);
      rethrow;
    }
  }

  Future<void> removeNote(VoiceNote note) async {
    await NativeExtras.call<void>('deleteNote', {'file': note.file});
    final old = notes;
    notes = notes.where((n) => n.file != note.file).toList();
    try {
      if (usesSqlite) await LocalDatabase.instance.remove('note', note.file);
      await _persist();
    } catch (_) {
      notes = old;
      rethrow;
    }
  }

  Future<void> configureReminder(bool enabled, int hour, int minute) {
    final time = hour * 60 + minute;
    return _setSchedule(
      goals.bedMinute == null ? goals : goals.withBedtime(time),
      enabled,
      time,
    );
  }

  Future<void> _setSchedule(SleepGoals value, bool enabled, int time) async {
    if (!ready) throw StateError(appStrings.sleepDiaryUnavailable);
    final old = (reminder, bedHour, bedMinute, goals, _reminderError);
    final hour = time ~/ 60, minute = time % 60;
    final schedule =
        enabled != reminder ||
        (enabled && (hour != bedHour || minute != bedMinute));
    Future<void> apply(bool active, int h, int m) => NativeExtras.call<void>(
      'bedtime',
      {'enabled': active, 'hour': h, 'minute': m},
    );
    // Editing a goal alone never opts into notifications.
    if (schedule) {
      await apply(enabled, hour, minute);
      _reminderError = null;
    }
    reminder = enabled;
    bedHour = hour;
    bedMinute = minute;
    goals = value;
    try {
      await _persist();
    } catch (_) {
      reminder = old.$1;
      bedHour = old.$2;
      bedMinute = old.$3;
      goals = old.$4;
      _reminderError = old.$5;
      if (schedule) {
        try {
          await apply(reminder, bedHour, bedMinute);
        } catch (_) {
          reminder = false;
          _reminderError = appStrings.bedtimeVerificationError;
          _notify();
        }
      }
      rethrow;
    }
  }

  Future<void> setFallingAsleepMinutes(int value) async {
    final previous = fallingAsleepMinutes;
    fallingAsleepMinutes = value.clamp(0, 120);
    try {
      await _persist();
    } catch (_) {
      fallingAsleepMinutes = previous;
      rethrow;
    }
  }

  List<SleepSession> sessionsFor(List<AlarmEvent> events) =>
      SleepSession.fromEvents(
        events,
        separateOccurrences: {
          for (final entry in entries)
            if (entry.separate) entry.occurrenceId,
        },
        canJoin: (previous, current) {
          final earlier = reviewFor(previous);
          if (earlier == null) return true;
          final later = reviewFor(current);
          if (later != null) return later.occurrenceId == earlier.occurrenceId;
          // A new alarm set after a recorded wake can be a short nap, even
          // if the replacement normally falls inside the re-arm window.
          final setup = current.latestSetupAt;
          return setup == null || setup.isBefore(earlier.wokeAt);
        },
      );

  /// A manual review may have been saved before this phone received the
  /// alarm history. Only suppress a second proposal near that wake time.
  /// Never relabel a manual sleep or rewrite its timestamps or identifiers.
  SleepEntry? reviewFor(SleepSession session) {
    final ids = session.occurrences.toSet();
    SleepEntry? manual;
    final at = session.lastEvent.at;
    final setup = session.latestSetupAt;
    for (final entry in entries) {
      if (ids.contains(entry.occurrenceId) ||
          entry.occurrences.any(ids.contains)) {
        return entry;
      }
      if (!entry.occurrenceId.startsWith('manual:') ||
          entry.separate ||
          (setup != null && !setup.isBefore(entry.wokeAt)) ||
          !at.isAfter(entry.bedAt)) {
        continue;
      }
      final gap = at.difference(entry.wokeAt).abs();
      if (gap <= const Duration(minutes: 30) &&
          (manual == null || gap < at.difference(manual.wokeAt).abs())) {
        manual = entry;
      }
    }
    return manual;
  }

  bool reported(String occurrence) =>
      skipped.contains(occurrence) ||
      entries.any(
        (e) =>
            e.occurrenceId == occurrence || e.occurrences.contains(occurrence),
      );
  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
