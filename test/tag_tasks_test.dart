import 'package:five_more/features/challenges/challenge_models.dart';
import 'package:five_more/features/challenges/nfc_task.dart';
import 'package:five_more/features/challenges/physical_tasks.dart';
import 'package:five_more/models/alarm.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('shake listens again exactly once after a full lock and unlock', (
    tester,
  ) async {
    const changes = MethodChannel('dev.fluttercommunity.plus/sensors/method');
    const events = EventChannel('dev.fluttercommunity.plus/sensors/user_accel');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var starts = 0, stops = 0;
    late MockStreamHandlerEventSink stream;
    messenger.setMockMethodCallHandler(changes, (_) async => null);
    messenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(
        onListen: (_, sink) {
          starts++;
          stream = sink;
        },
        onCancel: (_) => stops++,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ShakeTask(
            difficulty: ChallengeDifficulty.easy,
            onComplete: () => fail('A single shake cannot dismiss an alarm'),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(starts, 1);
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
      await tester.pump();
    }
    expect(starts, 2);
    expect(stops, 1);
    stream.success(<double>[12, 0, 0, 1234567]);
    await tester.pumpAndSettle();
    expect(find.text('8%'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(stops, 2);
  });

  test(
    'pair only one QR, match any visible QR including legacy plain codes',
    () {
      expect(matchQrCode(['other', 'mine'], null), isNull);
      expect(matchQrCode(['other', 'mine'], 'mine'), 'mine');
      expect(matchQrCode(['other', 'mine'], qrFingerprint('mine')), 'mine');
      expect(
        matchQrCode([qrFingerprint('mine')], qrFingerprint('mine')),
        isNull,
      );
      expect(matchQrCode(['', 'only', 'only'], null), 'only');
    },
  );

  test('NFC stays explicit, persisted, and out of randomized mixes', () {
    final alarm = Alarm.fresh().copyWith(
      dismissalMode: 'challenge',
      challengeKind: ChallengeKind.mixed,
      mixOrder: [ChallengeKind.nfc],
      nfcDigest: 'a' * 64,
    );
    final loaded = Alarm.fromJson(alarm.toJson());
    expect(loaded.uses(ChallengeKind.nfc), isTrue);
    expect(loaded.nfcDigest, 'a' * 64);
    expect(loaded.fixedChallenge, isTrue);
    for (final level in ChallengeDifficulty.values) {
      expect(
        ChallengeSession(kind: ChallengeKind.mixed, difficulty: level).rounds,
        isNot(contains(ChallengeKind.nfc)),
      );
    }
  });

  testWidgets(
    'pairing requires two matching tag IDs and rejects rotating ones',
    (tester) async {
      const channel = MethodChannel('five_more/nfc');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final readings = ['a' * 64, 'b' * 64, 'c' * 64, 'c' * 64];
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method == 'scan' ? readings.removeAt(0) : null,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      String? paired;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: NfcTask(onMatched: (digest) => paired = digest)),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.tap(find.byKey(const ValueKey('nfc-scan')));
        await tester.pumpAndSettle();
        expect(paired, i == 3 ? 'c' * 64 : null);
      }
    },
  );

  testWidgets('wrong NFC tag costs one mistake and cannot dismiss', (
    tester,
  ) async {
    const channel = MethodChannel('five_more/nfc');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async => 'b' * 64);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    var failures = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NfcTask(
            expected: 'a' * 64,
            onMistake: () => failures++,
            onMatched: (_) => fail('wrong tag accepted'),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('nfc-scan')));
    await tester.pumpAndSettle();
    expect(failures, 1);
  });
}
