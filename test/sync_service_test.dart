import 'dart:async';
import 'dart:convert';

import 'package:five_more/services/local_database.dart';
import 'package:five_more/services/sleep_journal.dart';
import 'package:five_more/models/sleep_entry.dart';
import 'package:five_more/services/sync_service.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  Future<SyncService> service(
    Future<http.Response> Function(http.Request) handle, {
    bool enabled = true,
    bool audio = false,
    bool diary = false,
  }) async {
    FlutterSecureStorage.setMockInitialValues({
      'five_more_sync_session': jsonEncode({
        'endpoint': 'https://sync.example.test',
        'token': 'test-session',
        'accountId': 'test-account',
        'sessionId': 'session',
      }),
    });
    await LocalDatabase.instance.setSetting('sync', {
      'enabled': enabled,
      'audioEnabled': audio,
      'journalEnabled': diary,
    });
    final sync = SyncService(clientFactory: () => MockClient(handle));
    addTearDown(sync.dispose);
    sync.setAlarmRinging(false);
    await sync.load(startPolling: false);
    return sync;
  }

  http.Response response(Object value, [int code = 200]) => http.Response(
    jsonEncode(value),
    code,
    headers: {'content-type': 'application/json'},
  );
  final event = {
    'eventId': 'event',
    'id': 'alarm',
    'occurrenceId': 'wake',
    'type': 'fired',
    'at': 1793200000000,
  };

  test(
    'disabled sync sends nothing and ordinary accounts cannot opt into audio',
    () async {
      var requests = 0;
      final sync = await service((_) async {
        requests++;
        return response({});
      }, enabled: false);
      await sync.sync();
      await expectLater(
        sync.setAudioEnabled(true),
        throwsA(isA<SyncFailure>()),
      );
      expect(requests, 0);
    },
  );

  test('successful sync acknowledges metadata and never reads ordinary-account audio', () async {
    final db = LocalDatabase.instance;
    await db.put('event', 'event', event, 1793200000000);
    await db.put('note', 'local.m4a', {
      'file': 'local.m4a',
      'at': 1,
      'seconds': 300,
    }, 1);
    final calls = <String>[];
    final sync = await service((request) async {
      calls.add(request.url.path);
      expect(request.headers['Authorization'], 'Bearer test-session');
      switch (request.url.path) {
        case '/v1/account':
          return response({'audioAllowed': false, 'sessions': []});
        case '/v1/bootstrap':
          return response({'records': [], 'cursor': 0});
        case '/v1/sync':
          final rows = jsonDecode(request.body)['records'] as List;
          expect(rows.map((r) => r['kind']), ['event']);
          return response({
            'accepted': [
              {'kind': 'event', 'id': 'event', 'revision': 1},
            ],
            'conflicts': [],
          });
        case '/v1/changes':
          return response({'records': [], 'cursor': 1, 'more': false});
        default:
          fail('Unexpected endpoint: ${request.url.path}');
      }
    }, audio: true);
    await sync.sync();
    expect(sync.error, isNull);
    expect(sync.audioEnabled, isFalse);
    expect(await db.pending(), isEmpty);
    expect((await db.pending(audio: true)).single['kind'], 'note');
    expect(calls.any((p) => p.contains('audio')), isFalse);
  });

  test(
    'lost response leaves pending data retryable without advancing the cursor',
    () async {
      final db = LocalDatabase.instance;
      await db.put('event', 'event', event, 1793200000000);
      await db.setSetting('sync_cursor', {'cursor': 12});
      final sync = await service((request) async {
        if (request.url.path == '/v1/account') {
          return response({'audioAllowed': false, 'sessions': []});
        }
        throw http.ClientException('offline');
      });
      await sync.sync();
      expect(sync.error, isNotNull);
      expect(await db.pending(), hasLength(1));
      expect((await db.setting('sync_cursor'))!['cursor'], 12);
    },
  );

  test('diary opt-in uploads earlier notes, restores other nights and syncs clearing a note', () async {
    final journal = SleepJournal();
    await journal.load();
    final wake = DateTime(2026, 11, 29, 7);
    final night = SleepEntry(
      occurrenceId: 'local',
      bedAt: wake.subtract(const Duration(hours: 8)),
      wokeAt: wake,
      sleepQuality: 5,
      wakeQuality: 4,
    );
    await journal.saveEntry(
      night,
      comment: 'Хорошо спалось',
      firstEstimate: {'source': 'habit', 'fallingAsleepMinutes': 20},
    );
    await journal.skip('skipped');
    final uploads = <Map<String, dynamic>>[];
    final cursors = <int>[];
    final sync = await service((request) async {
      switch (request.url.path) {
        case '/v1/account':
          return response({
            'journalSupported': true,
            'audioAllowed': false,
            'sessions': [],
          });
        case '/v1/bootstrap':
          return response({
            'records': [
              {
                'kind': 'sleep',
                'id': 'remote',
                'at': wake.millisecondsSinceEpoch,
                'revision': 1,
                'deleted': false,
                'data': {
                  ...night.toJson(),
                  'occurrenceId': 'remote',
                  'wakeQuality': 2,
                },
              },
            ],
            'cursor': 25,
          });
        case '/v1/sync':
          final rows =
              (jsonDecode(utf8.decode(request.bodyBytes))['records'] as List)
                  .cast<Map<String, dynamic>>();
          uploads.addAll(rows);
          return response({
            'accepted': [
              for (final row in rows)
                {
                  'kind': row['kind'],
                  'id': row['id'],
                  'revision': (row['revision'] as int) + 1,
                },
            ],
            'conflicts': [],
          });
        case '/v1/changes':
          if (!request.url.queryParameters.containsKey('journal_only')) {
            return response({'records': [], 'cursor': 25, 'more': false});
          }
          final cursor = int.parse(request.url.queryParameters['cursor']!);
          cursors.add(cursor);
          return response({
            'records': [
              if (cursor == 0)
                {
                  'kind': 'journal',
                  'id': 'remote',
                  'at': 5,
                  'revision': 1,
                  'deleted': false,
                  'data': {
                    'occurrenceId': 'remote',
                    'at': 5,
                    'comment': 'Со второго телефона',
                  },
                },
            ],
            'cursor': 6,
            'more': false,
          });
        default:
          fail('Unexpected endpoint ${request.url.path}');
      }
    });
    await sync.sync();
    expect(sync.error, isNull);
    expect(uploads.single['kind'], 'sleep');
    expect(uploads.single['data']['sleepQuality'], 5);
    expect(jsonEncode(uploads), isNot(contains('Хорошо спалось')));
    expect(cursors, isEmpty);
    uploads.clear();
    final synced = Completer<void>();
    void onSync() {
      if (!sync.busy && cursors.isNotEmpty && !synced.isCompleted) {
        synced.complete();
      }
    }

    sync.addListener(onSync);
    await sync.setJournalEnabled(true);
    await synced.future;
    sync.removeListener(onSync);
    await journal.refreshSyncedReviews();
    expect(sync.error, isNull);
    expect(journal.comments['remote'], 'Со второго телефона');
    expect(
      journal.entries.firstWhere((e) => e.occurrenceId == 'remote').wakeQuality,
      2,
    );
    expect(cursors, [0]);
    expect(
      uploads.where((r) => r['id'] == 'skipped').single['data']['skipped'],
      true,
    );
    final uploaded = uploads.where((r) => r['id'] == 'local').single['data'];
    expect(uploaded['comment'], 'Хорошо спалось');
    expect(uploaded['estimate']['source'], 'habit');
    expect(uploaded['timeZone']['wakeAt'], wake.millisecondsSinceEpoch);
    uploads.clear();
    await journal.saveEntry(night, comment: '');
    await sync.sync();
    expect(uploads.single['kind'], 'journal');
    expect(uploads.single['data'].containsKey('comment'), false);
    expect(uploads.single['revision'], 1);
    expect(cursors, [0, 6]);
    await sync.setJournalEnabled(false);
    await journal.saveEntry(night, comment: 'Только на телефоне');
    uploads.clear();
    await sync.sync();
    expect(uploads, isEmpty);
    expect(cursors, [0, 6]);
    journal.dispose();
  });

  test(
    'an older server continues syncing ratings and leaves diary notes queued',
    () async {
      final db = LocalDatabase.instance;
      await db.put('sleep', 'night', {'occurrenceId': 'night'}, 1);
      await db.saveJournalDetails(['night'], {'comment': 'Личная заметка'});
      final sync = await service((request) async {
        switch (request.url.path) {
          case '/v1/account':
            return response({'audioAllowed': false, 'sessions': []});
          case '/v1/bootstrap':
            return response({'records': [], 'cursor': 0});
          case '/v1/changes':
            expect(
              request.url.queryParameters.containsKey('journal_only'),
              isFalse,
            );
            return response({'records': [], 'cursor': 1, 'more': false});
          case '/v1/sync':
            final records = jsonDecode(request.body)['records'] as List;
            expect(records.single['kind'], 'sleep');
            return response({
              'accepted': [
                {'id': 'night', 'kind': 'sleep', 'revision': 1},
              ],
              'conflicts': [],
            });
          default:
            fail('Unexpected request');
        }
      }, diary: true);
      await sync.sync();
      expect(sync.error, contains('обновить сервер'));
      expect((await db.pending(journal: true)).single['kind'], 'journal');
      expect(await db.setting('journal_cursor'), isNull);
    },
  );

  test(
    'ringing cancels a response before it can persist or start another request',
    () async {
      final received = Completer<void>(), release = Completer<http.Response>();
      var requests = 0;
      final sync = await service((request) async {
        requests++;
        received.complete();
        return release.future;
      });
      final pending = sync.sync();
      await received.future;
      sync.setAlarmRinging(true);
      release.complete(response({'audioAllowed': true, 'sessions': []}));
      await pending;
      expect(requests, 1);
      expect(sync.audioAllowed, isFalse);
      expect(sync.lastSynced, isNull);
      await sync.sync();
      expect(requests, 1);
    },
  );

  test(
    'a recovery key is never sent to a server different from the bound history',
    () async {
      await LocalDatabase.instance.setSetting('sync_binding', {
        'accountId': 'account',
        'endpoint': 'https://original.example.test',
      });
      var requests = 0;
      final sync = SyncService(
        clientFactory: () => MockClient((_) async {
          requests++;
          return response({});
        }),
      );
      addTearDown(sync.dispose);
      sync.setAlarmRinging(false);
      sync.configureEndpoint('https://different.example.test');
      await expectLater(
        sync.recover('synthetic-recovery-key'),
        throwsA(isA<SyncFailure>()),
      );
      expect(requests, 0);
    },
  );

  test('server redirects are not followed with the bearer token', () async {
    final sync = await service((request) async {
      expect(request.followRedirects, isFalse);
      return http.Response(
        '',
        307,
        headers: {'location': 'https://elsewhere.example.test'},
      );
    });
    await sync.sync();
    expect(sync.error, isNotNull);
    expect(sync.lastSynced, isNull);
  });
}
