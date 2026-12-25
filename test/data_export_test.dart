import 'dart:convert';

import 'package:five_more/models/alarm.dart';
import 'package:five_more/services/data_export.dart';
import 'package:five_more/services/local_database.dart';
import 'package:five_more/services/sync_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('full local export pages tied timestamps, excludes hidden data and protects CSV', () async {
    final db = LocalDatabase.instance;
    await db.saveAlarmState({}, [
      for (var i = 0; i < 611; i++)
        {
          'eventId': 'evt$i',
          'id': 'clock',
          'occurrenceId': 'ring$i',
          'type': 'fired',
          'at': 2000,
        },
      {
        'eventId': 'preview-event',
        'id': 'preview:checked',
        'occurrenceId': 'test',
        'type': 'fired',
        'at': 2000,
      },
    ]);
    await db.put('journal', 'night', {
      'occurrenceId': 'night',
      'comment': '=test,"line"\nend',
      'at': 4000,
    }, 4000);
    await db.put('note', 'n', {
      'file': 'private.m4a',
      'at': 3000,
      'seconds': 5,
    }, 3000);
    await db.setSetting('sync_binding', {'accountId': 'not-for-export'});
    final cfg = DataExport.alarmFields(
      const Alarm(
        id: 'x',
        hour: 7,
        minute: 0,
        qrValue: 'test-code',
        nfcDigest: 'test-tag',
        background: 'private.jpg',
        sound: 'file:private.audio',
      ),
    );
    expect(cfg.keys, isNot(contains('qrValue')));
    expect(cfg.keys, isNot(contains('nfcDigest')));
    final files = <String, String>{};
    final calls = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('five_more/export');
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'append') {
        final name = call.arguments['file'] as String;
        files[name] =
            (files[name] ?? '') +
            utf8.decode(call.arguments['bytes'] as Uint8List);
      }
      if (call.method == 'save') {
        expect(call.arguments['audio'], isEmpty);
        expect(
          jsonDecode(call.arguments['manifest'] as String)['counts']['event'],
          611,
        );
        return 0;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final export = DataExport(
      db,
      SyncService.instance,
      canContinue: () => true,
    );
    expect(
      await export.save(
        journal: false,
        audio: false,
        cloud: false,
        preferences: {
          'alarms': [cfg],
        },
      ),
      0,
    );
    expect(
      files.keys,
      unorderedEquals([
        'event.csv',
        'event.json',
        'sleep.csv',
        'sleep.json',
        'settings.json',
      ]),
    );
    final events = jsonDecode(files['event.json']!) as List;
    expect(events.map((e) => e['eventId']).toSet(), hasLength(611));
    expect(
      files.values.join(),
      isNot(
        contains(
          RegExp(
            'private|not-for-export|test-code|test-tag|=test|preview-event',
          ),
        ),
      ),
    );
    expect(calls.last, 'end');
    files.clear();
    await export.save(journal: true, audio: false, cloud: false);
    expect(files['journal.csv'], contains("\"'=test,\"\"line\"\""));
    expect(
      jsonDecode(files['journal.json']!)[0]['comment'],
      '=test,"line"\nend',
    );
    expect(files.containsKey('settings.json'), isFalse);
  });

  test('stops local export on alarm before opening document picker', () async {
    final calls = <String>[];
    const channel = MethodChannel('five_more/export');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final exporter = DataExport(
      LocalDatabase.instance,
      SyncService.instance,
      canContinue: () => !calls.contains('append'),
    );
    await expectLater(
      exporter.save(journal: false, audio: false, cloud: false),
      throwsA(isA<ExportInterrupted>()),
    );
    expect(calls, ['begin', 'append', 'end']);
  });
}
