import 'dart:async';
import 'dart:convert';

import 'package:five_more/features/sync/sync_screen.dart';
import 'package:five_more/l10n/strings.dart';
import 'package:five_more/services/local_database.dart';
import 'package:five_more/services/sleep_journal.dart';
import 'package:five_more/models/sleep_entry.dart';
import 'package:five_more/services/sync_service.dart';
import 'package:five_more/services/native_extras.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  const origin = 'https://sync.example.test';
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

  test(
    'recovery resumes from secure storage without replaying the old key',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      const attempt = {
        'accountId': 'recovered',
        'token': 'next-token',
        'recoveryKey': 'next-key',
      };
      var prepares = 0, confirms = 0;
      Future<http.Response> handle(http.Request request) async {
        expect(request.url.origin, origin);
        expect(request.headers.containsKey('Authorization'), isFalse);
        final body = jsonDecode(request.body) as Map;
        if (request.url.path == '/v1/auth/recover/prepare') {
          prepares++;
          expect(body['recoveryKey'], 'old-key');
          return response(attempt);
        }
        expect(request.url.path, '/v1/auth/recover/confirm');
        expect(body['recoveryKey'], 'next-key');
        expect(body['token'], 'next-token');
        final staged = jsonDecode(
          (await const FlutterSecureStorage().read(
            key: 'five_more_sync_session',
          ))!,
        ) as Map;
        expect(staged['recovering'], isTrue);
        expect(staged['endpoint'], origin);
        if (++confirms == 1) throw http.ClientException('lost reply');
        return response({
          'token': 'next-token',
          'accountId': 'recovered',
          'sessionId': 'next-session',
        });
      }

      Future<SyncService> open() async {
        final sync = SyncService(clientFactory: () => MockClient(handle));
        addTearDown(sync.dispose);
        sync.setAlarmRinging(false);
        await sync.load(startPolling: false);
        return sync;
      }

      final sync = await open();
      sync.configureEndpoint(origin);
      await expectLater(
        sync.recover('old-key'),
        throwsA(isA<http.ClientException>()),
      );
      expect(sync.signedIn, isFalse);
      final resumed = await open();
      expect(resumed.recoveryInProgress, isTrue);
      expect(
        () => resumed.configureEndpoint('https://different.example.test'),
        throwsA(isA<SyncFailure>()),
      );
      expect(await resumed.resumeRecovery(), 'next-key');
      expect(resumed.signedIn, isTrue);
      expect(resumed.pendingRecoveryKey, 'next-key');
      expect(resumed.recoveryInProgress, isFalse);
      expect(prepares, 1);
      expect(confirms, 2);
      final beforeSave = await open();
      await expectLater(beforeSave.signOut(), throwsA(isA<SyncFailure>()));
      await expectLater(
        beforeSave.revokeSession('next-session'),
        throwsA(isA<SyncFailure>()),
      );
      expect(beforeSave.signedIn, isTrue);
      expect(beforeSave.pendingRecoveryKey, 'next-key');
      await beforeSave.acknowledgeRecoveryKey();
      final reopened = await open();
      expect(reopened.pendingRecoveryKey, isNull);
      expect(reopened.accountId, 'recovered');
      expect(reopened.historyBound, isTrue);
    },
  );

  test(
    'legacy server never falls through to a destructive one-step recovery',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final calls = <String>[];
      final sync = SyncService(
        clientFactory: () => MockClient((req) async {
          calls.add(req.url.path);
          return response({}, 404);
        }),
      );
      addTearDown(sync.dispose);
      sync.configureEndpoint(origin);
      sync.setAlarmRinging(false);
      await expectLater(sync.recover('test-key'), throwsA(isA<SyncFailure>()));
      expect(calls, ['/v1/auth/recover/prepare']);
      expect(sync.recoveryInProgress, isFalse);
    },
  );

  test(
    'uncommitted recovery expiry leaves the phone free to start over',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final sync = SyncService(
        clientFactory: () => MockClient(
          (req) async => req.url.path.endsWith('/prepare')
              ? response({
                  'accountId': 'account',
                  'recoveryKey': 'tentative',
                  'token': 'tentative-token',
                })
              : response({'detail': 'recovery_expired'}, 410),
        ),
      );
      addTearDown(sync.dispose);
      sync.configureEndpoint(origin);
      sync.setAlarmRinging(false);
      await expectLater(sync.recover('key'), throwsA(isA<SyncFailure>()));
      expect(sync.signedIn, isFalse);
      expect(sync.recoveryInProgress, isFalse);
      expect(
        await const FlutterSecureStorage().read(key: 'five_more_sync_session'),
        isNull,
      );
    },
  );

  const recording = 'recording.m4a';
  Future<void> putRecording() => LocalDatabase.instance
      .receive({
        'kind': 'note',
        'id': recording,
        'at': 1,
        'revision': 1,
        'deleted': false,
        'data': {'file': recording, 'seconds': 1, 'at': 1},
      })
      .then((_) {});

  for (final scenario in [
    'restore',
    'lost receipt',
    'lost receipt before deletion',
  ]) {
    test(
      'audio off still sends a confirmed deletion after $scenario',
      () async {
        final db = LocalDatabase.instance;
        final restored = scenario == 'restore';
        final data = {'file': recording, 'at': 1, 'seconds': 1};
        final serverNote = {
          'kind': 'note',
          'id': recording,
          'at': 1,
          'revision': 3,
          'deleted': false,
          // Server JSON order can differ from the original client payload.
          'data': {'seconds': 1, 'at': 1, 'file': recording},
        };
        if (restored) {
          await putRecording();
        } else {
          await db.put('note', recording, data, 1);
        }
        await db.setSetting('sync_cursor', {'cursor': 8});
        var attempts = 0, deletions = 0;
        final sync = await service((req) async {
          switch (req.url.path) {
            case '/v1/account':
              return response({
                'sessions': [],
                'audioAllowed': true,
                if (restored) 'restoreGeneration': 'restored',
              });
            case '/v1/bootstrap':
              expect(restored, isTrue);
              return response({
                'cursor': 9,
                'records': [serverNote],
              });
            case '/v1/changes':
              final cursor = req.url.queryParameters['cursor'];
              return response({
                'cursor': 9,
                'more': false,
                'records': [if (cursor == '8' && attempts == 1) serverNote],
              });
            case '/v1/sync':
              final rows = (jsonDecode(req.body)['records'] as List)
                  .cast<Map>();
              final row = rows.single;
              expect(row['id'], recording);
              if (row['deleted'] == false) {
                attempts++;
                throw http.ClientException('lost reply to metadata');
              }
              expect(row['revision'], 3);
              deletions++;
              return response({
                'accepted': [
                  {'kind': 'note', 'id': recording, 'revision': 4},
                ],
                'conflicts': [],
              });
            default:
              fail('No recording bytes may be transferred');
          }
        }, audio: !restored);
        await sync.sync();
        if (!restored) {
          expect(sync.error, isNotNull);
          await sync.setAudioEnabled(false);
          if (scenario == 'lost receipt before deletion') await sync.sync();
        }
        expect(sync.audioEnabled, isFalse);
        await db.remove('note', recording);
        // Metadata for a local-only file must not be sent as a tombstone.
        await db.put('note', 'private.m4a', {
          'file': 'private.m4a',
          'at': 1,
          'seconds': 5,
        }, 1);
        await db.remove('note', 'private.m4a');
        await sync.sync();
        expect(sync.error, isNull);
        expect(deletions, 1);
        expect(attempts, restored ? 0 : 1);
        expect(await db.pending(), isEmpty);
        expect(await db.records('note'), isEmpty);
        await sync.sync();
        expect(deletions, 1);
      },
    );
  }

  Future<http.Response> audioApi(
    http.Request request, {
    bool uploaded = false,
  }) async {
    switch (request.url.path) {
      case '/v1/account':
        return response({
          'audioAllowed': true,
          'sessions': [],
          'audioFiles': [if (uploaded) recording],
        });
      case '/v1/bootstrap':
      case '/v1/changes':
        return response({'records': [], 'cursor': 1, 'more': false});
      default:
        fail('Unexpected call ${request.url.path}');
    }
  }

  void mockNoteRead(Future<Uint8List?> Function() read) {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(NativeExtras.channel, (call) async {
      expect(call.method, 'readNote');
      return read();
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(NativeExtras.channel, null),
    );
  }

  for (final cancel in [
    'audio',
    'all',
    'ring',
    'deleted',
    'background',
    'background then foreground',
    'ring then dismiss',
    'audio off then on',
    'sync off then on',
  ]) {
    test(
      'a recording is not uploaded after $cancel while reading it',
      () async {
        await putRecording();
        final started = Completer<void>(), release = Completer<void>();
        mockNoteRead(() async {
          started.complete();
          await release.future;
          return Uint8List(20);
        });
        var puts = 0;
        final sync = await service((request) async {
          if (request.method == 'PUT') {
            puts++;
            return response({});
          }
          return audioApi(request);
        }, audio: true);
        final task = sync.sync();
        await started.future.timeout(const Duration(seconds: 5));
        switch (cancel) {
          case 'audio':
            await sync.setAudioEnabled(false);
          case 'all':
            await sync.setEnabled(false);
          case 'ring':
            sync.setAlarmRinging(true);
          case 'deleted':
            await LocalDatabase.instance.remove('note', recording);
          case 'background':
            sync.setForeground(false);
          case 'background then foreground':
            sync.setForeground(false);
            sync.setForeground(true);
          case 'ring then dismiss':
            sync.setAlarmRinging(true);
            sync.setAlarmRinging(false);
          case 'audio off then on':
            await sync.setAudioEnabled(false);
            await sync.setAudioEnabled(true);
          case 'sync off then on':
            await sync.setEnabled(false);
            await sync.setEnabled(true);
        }
        release.complete();
        await task;
        expect(puts, 0);
        expect(sync.lastSynced, isNull);
        if (cancel == 'deleted') {
          expect(sync.audioStates[recording]?.state, AudioSyncState.deleting);
        }
        expect(await LocalDatabase.instance.setting('uploaded_audio'), isNull);
      },
    );
  }

  for (final revokeAudioOnly in [true, false]) {
    final toggle = revokeAudioOnly ? 'audio' : 'history';
    testWidgets(
      'manual sync allows revoking $toggle during a pending native note read',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 1400);
        addTearDown(tester.view.reset);
        await tester.runAsync(putRecording);
        final started = Completer<void>(), release = Completer<void>();
        mockNoteRead(() async {
          started.complete();
          await release.future;
          return Uint8List(20);
        });
        var puts = 0;
        final sync = (await tester.runAsync(
          () => service((request) async {
            if (request.method == 'PUT') {
              puts++;
              return response({});
            }
            return audioApi(request);
          }, audio: true),
        ))!;
        await tester.pumpWidget(MaterialApp(home: SyncScreen(sync: sync)));
        await tester.pumpAndSettle();
        final master = find.widgetWithText(
          SwitchListTile,
          appStrings.historyAndSleepRatings,
        );
        final audio = find.widgetWithText(
          SwitchListTile,
          appStrings.uploadVoiceRecordings,
        );
        await tester.ensureVisible(find.text(appStrings.syncNow));
        await tester.pumpAndSettle();
        await tester.tap(find.text(appStrings.syncNow));

        Future<void> waitFor(bool Function() done) async {
          for (var i = 0; i < 100 && !done(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pump(const Duration(milliseconds: 16));
          }
          expect(done(), isTrue);
        }

        await waitFor(() => started.isCompleted);
        expect(sync.busy, isTrue);
        final target = revokeAudioOnly ? audio : master;
        await tester.ensureVisible(target);
        // The operation is deliberately pending. Its progress indicator can
        // keep scheduling frames until the fake file read has completed.
        await tester.pump();
        final canRevoke =
            tester.widget<SwitchListTile>(target).onChanged != null;
        await tester.tap(target);
        await tester.pump();
        release.complete();
        await waitFor(() => !sync.busy);
        await tester.pumpAndSettle();
        expect(canRevoke, isTrue);
        expect(revokeAudioOnly ? sync.audioEnabled : sync.enabled, isFalse);
        expect(puts, 0);
        expect(sync.lastSynced, isNull);
        final settings = await tester.runAsync(
          () => LocalDatabase.instance.setting('sync'),
        );
        expect(
          settings![revokeAudioOnly ? 'audioEnabled' : 'enabled'],
          isFalse,
        );
        expect(
          await tester.runAsync(
            () => LocalDatabase.instance.setting('uploaded_audio'),
          ),
          isNull,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  test(
    'failed SQLite consent write does not restart an old audio upload',
    () async {
      await putRecording();
      var puts = 0;
      Future<http.Response> handle(http.Request req) async {
        if (req.method == 'PUT') {
          puts++;
          return response({});
        }
        return audioApi(req);
      }

      final sync = await service(handle, audio: true);
      final db = await LocalDatabase.instance.database;
      await db.execute("""
      CREATE TEMP TRIGGER fail_sync_write BEFORE INSERT ON settings
      WHEN NEW.key = 'sync'
      BEGIN SELECT RAISE(FAIL, 'test write refused'); END
    """);
      final started = Completer<void>(), release = Completer<void>();
      mockNoteRead(() async {
        if (!started.isCompleted) started.complete();
        await release.future;
        return Uint8List(20);
      });
      final work = sync.sync();
      await started.future.timeout(const Duration(seconds: 5));
      await expectLater(sync.setAudioEnabled(false), throwsA(anything));
      release.complete();
      await work;
      expect(puts, 0);
      await db.execute('DROP TRIGGER fail_sync_write');
      final reopened = SyncService(clientFactory: () => MockClient(handle));
      addTearDown(reopened.dispose);
      reopened.setAlarmRinging(false);
      await reopened.load(startPolling: false);
      await reopened.sync();
      expect(puts, 0);
      expect(reopened.audioEnabled, isFalse);
    },
  );

  test('unknown missing audio is reported, confirmed remote audio needs no local read', () async {
    await putRecording();
    var reads = 0, uploaded = false;
    mockNoteRead(() async {
      reads++;
      return null;
    });
    final sync = await service(
      (req) => audioApi(req, uploaded: uploaded),
      audio: true,
    );
    await sync.sync();
    expect(sync.error, isNotNull);
    expect(sync.audioStates[recording]?.state, AudioSyncState.unavailable);
    expect(sync.lastSynced, isNull);
    uploaded = true;
    await sync.sync();
    expect(sync.error, isNull);
    expect(sync.audioStates[recording]?.state, AudioSyncState.uploaded);
    expect(sync.lastSynced, isNotNull);
    expect(reads, 1);
  });

  test('restored server replays earlier acknowledged events and resets both cursors', () async {
    final db = LocalDatabase.instance;
    await db.receive({
      'kind': 'event',
      'id': 'event',
      'revision': 3,
      'at': event['at'],
      'deleted': false,
      'data': event,
    });
    for (final name in ['sync_cursor', 'journal_cursor']) {
      await db.setSetting(name, {'cursor': 99});
    }
    await db.setSetting('uploaded_audio', {'old': true});
    var uploads = 0;
    final sync = await service((req) async {
      switch (req.url.path) {
        case '/v1/account':
          return response({'sessions': [], 'restoreGeneration': 'restored'});
        case '/v1/bootstrap':
          return response({'cursor': 1, 'records': []});
        case '/v1/sync':
          uploads++;
          final body = jsonDecode(req.body) as Map;
          expect(body['restoreGeneration'], 'restored');
          expect((body['records'] as List).single['revision'], 0);
          return response({
            'accepted': [
              {'kind': 'event', 'id': 'event', 'revision': 1},
            ],
            'conflicts': [],
          });
        case '/v1/changes':
          return response({'cursor': 2, 'records': [], 'more': false});
        default:
          fail('unexpected path');
      }
    });
    await sync.sync();
    await sync.sync();
    expect(sync.error, isNull);
    expect(uploads, 1);
    expect((await db.setting('sync_cursor'))!['cursor'], 2);
    expect(await db.setting('journal_cursor'), isNull);
    expect(await db.setting('uploaded_audio'), isNull);
  });

  test(
    'conflicts compare each version and do not block unrelated pages',
    () async {
      final db = LocalDatabase.instance;
      await db.saveJournalDetails(['night-1', 'night-2'], {'comment': 'phone'});
      for (var i = 1; i <= 100; i++) {
        await db.put('event', 'id-$i', {...event, 'eventId': 'id-$i'}, i);
      }
      final sync = await service((req) async {
        switch (req.url.path) {
          case '/v1/account':
            return response({'sessions': [], 'journalSupported': true});
          case '/v1/bootstrap':
          case '/v1/changes':
            return response({'cursor': 1, 'records': [], 'more': false});
          case '/v1/sync':
            final rows = (jsonDecode(req.body)['records'] as List).cast<Map>();
            return response({
              'accepted': [
                for (final row in rows.where((r) => r['kind'] == 'event'))
                  {'kind': 'event', 'id': row['id'], 'revision': 1},
              ],
              'conflicts': [
                for (final row in rows.where((r) => r['kind'] == 'journal'))
                  {
                    'kind': 'journal',
                    'id': row['id'],
                    'at': 1,
                    'revision': 2,
                    'deleted': false,
                    'data': {
                      'occurrenceId': row['id'],
                      'at': 1,
                      'comment': 'server',
                    },
                  },
              ],
            });
          default:
            fail('unexpected path');
        }
      }, diary: true);
      await sync.sync();
      expect(sync.conflicts, hasLength(2));
      expect(await db.pending(), isEmpty);
      await sync.resolveConflict(sync.conflicts.first, keepLocal: false);
      expect(sync.conflicts, hasLength(1));
      final conflict = sync.conflicts.single;
      expect(conflict.local['id'], 'night-2');
      await db.saveJournalDetails(['night-2'], {'comment': 'newer edit'});
      await expectLater(
        sync.resolveConflict(conflict, keepLocal: false),
        throwsA(isA<SyncFailure>()),
      );
      final comments = (await db.sleepReviews())['comments'] as Map;
      expect(comments['night-1'], 'server');
      expect(comments['night-2'], 'newer edit');
    },
  );

  test('explicit unlink leaves previous records local, including later edits and audio', () async {
    final db = LocalDatabase.instance;
    await db.setSetting('sync_binding', {
      'endpoint': origin,
      'accountId': 'test-account',
    });
    await db.put('event', 'event', event, 1);
    await putRecording();
    final sync = await service((req) async => response({}));
    await expectLater(sync.detachHistory(), throwsA(isA<SyncFailure>()));
    await sync.signOut();
    expect(sync.historyBound, isTrue);
    await sync.detachHistory();
    expect(sync.historyBound, isFalse);
    expect(await db.setting('sync_binding'), isNull);
    await db.saveJournalDetails(['wake'], {'comment': 'detached'});
    expect(await db.pending(audio: true, journal: true), isEmpty);
    expect(await db.records('event'), hasLength(1));
    expect(await db.records('note'), hasLength(1));
  });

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
