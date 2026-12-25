import 'dart:async';
import 'dart:convert';

import 'package:five_more/services/sync_service.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// Model an unsuccessful atomic write without relying on a device keystore.
class _Vault implements FlutterSecureStorage {
  _Vault({this.failOnWrite});
  final int? failOnWrite;
  int writes = 0;
  bool readBlocked = false;
  String? stored;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #read) {
      if (readBlocked) return Future<String?>.error(StateError('Locked'));
      return Future<String?>.value(stored);
    }
    if (invocation.memberName == #write) {
      if (++writes == failOnWrite) {
        return Future<void>.error(StateError('Storage unavailable'));
      }
      stored = invocation.namedArguments[#value] as String?;
      return Future<void>.value();
    }
    return super.noSuchMethod(invocation);
  }
}

void main() {
  const endpoint = 'https://sync.example.test';
  const prepare = '/v1/auth/recover/prepare';
  const confirm = '/v1/auth/recover/confirm';
  const attempt = {
    'accountId': 'example',
    'recoveryKey': 'synthetic-successor',
    'token': 'synthetic-pending',
  };
  const session = {
    'accountId': 'example',
    'sessionId': 'replacement',
    'token': 'synthetic-pending',
  };

  http.Response ok(Map<String, String> body) =>
      http.Response(jsonEncode(body), 200);

  Future<SyncService> open(
    _Vault vault,
    Future<http.Response> Function(http.Request) handler,
  ) async {
    final service = SyncService(
      secureStorage: vault,
      clientFactory: () => MockClient(handler),
    );
    addTearDown(service.dispose);
    service.setAlarmRinging(false);
    await service.load(startPolling: false);
    if (!service.signedIn && !service.recoveryInProgress) {
      service.configureEndpoint(endpoint);
    }
    return service;
  }

  test('a lost prepare reply keeps the original key usable', () async {
    final vault = _Vault();
    final paths = <String>[];
    final service = await open(vault, (request) async {
      paths.add(request.url.path);
      if (paths.length == 1) throw http.ClientException('lost reply');
      return ok(request.url.path == prepare ? attempt : session);
    });
    await expectLater(
      service.recover('synthetic-original'),
      throwsA(isA<http.ClientException>()),
    );
    expect(vault.writes, 0);
    expect(service.recoveryInProgress, isFalse);
    expect(service.signedIn, isFalse);
    await service.recover('synthetic-original');
    expect(paths, [prepare, prepare, confirm]);
    expect(service.signedIn, isTrue);
  });

  test('failed staging never submits a confirmation', () async {
    final vault = _Vault(failOnWrite: 1);
    final paths = <String>[];
    final service = await open(vault, (request) async {
      paths.add(request.url.path);
      return ok(request.url.path == prepare ? attempt : session);
    });
    await expectLater(
      service.recover('synthetic-original'),
      throwsA(isA<StateError>()),
    );
    expect(paths, [prepare]);
    expect(vault.stored == null, isTrue);
    expect(service.recoveryInProgress, isFalse);
    await service.recover('synthetic-original');
    expect(paths, [prepare, prepare, confirm]);
    expect(service.signedIn, isTrue);
  });

  test('failed local session write resumes the exact confirmation', () async {
    final vault = _Vault(failOnWrite: 2);
    final paths = <String>[];
    Future<http.Response> handle(http.Request request) async {
      paths.add(request.url.path);
      if (request.url.path == prepare) return ok(attempt);
      final body = jsonDecode(request.body) as Map;
      expect(body['token'] == attempt['token'], isTrue);
      expect(body['recoveryKey'] == attempt['recoveryKey'], isTrue);
      return ok(session);
    }

    final service = await open(vault, handle);
    await expectLater(
      service.recover('synthetic-original'),
      throwsA(isA<StateError>()),
    );
    final reopened = await open(vault, handle);
    expect(reopened.recoveryInProgress, isTrue);
    await reopened.resumeRecovery();
    expect(reopened.signedIn, isTrue);
    expect(paths, [prepare, confirm, confirm]);
  });

  test(
    'unreadable pending recovery is protected until a successful reload',
    () async {
      final vault = _Vault();
      var prepares = 0, confirms = 0;
      Future<http.Response> handle(http.Request request) async {
        if (request.url.path == prepare) {
          prepares++;
          return ok(attempt);
        }
        if (++confirms == 1) throw http.ClientException('Lost confirmation');
        return ok(session);
      }

      final first = await open(vault, handle);
      await expectLater(
        first.recover('original'),
        throwsA(isA<http.ClientException>()),
      );
      final staged = vault.stored;
      vault.readBlocked = true;
      final next = SyncService(
        secureStorage: vault,
        clientFactory: () => MockClient(handle),
      );
      addTearDown(next.dispose);
      next.setAlarmRinging(false);
      await next.load(startPolling: false);
      expect(next.error, isNotNull);
      try {
        next.configureEndpoint(endpoint);
      } on SyncFailure {
        // The failed load may already have disabled endpoint selection.
      }
      await expectLater(next.recover('other'), throwsA(isA<SyncFailure>()));
      await expectLater(next.login(), throwsA(isA<SyncFailure>()));
      await expectLater(next.register(), throwsA(isA<SyncFailure>()));
      await expectLater(next.signOut(), throwsA(isA<SyncFailure>()));
      expect(vault.stored == staged, isTrue);
      expect(prepares, 1);
      vault.readBlocked = false;
      await next.load(startPolling: false);
      expect(next.error, isNull);
      expect(next.recoveryInProgress, isTrue);
      await next.resumeRecovery();
      expect(confirms, 2);
      expect(next.signedIn, isTrue);
    },
  );

  test(
    'reopening settings cannot supersede a pending identity change',
    () async {
      final vault = _Vault();
      final paths = <String>[];
      final preparing = Completer<void>();
      final confirming = Completer<void>();
      final continuePrepare = Completer<void>();
      final continueConfirm = Completer<void>();
      final service = await open(vault, (request) async {
        expect(request.url.origin, endpoint);
        paths.add(request.url.path);
        if (request.url.path == prepare) {
          if (preparing.isCompleted) fail('Unexpected second prepare');
          preparing.complete();
          await continuePrepare.future;
          return ok(attempt);
        }
        if (confirming.isCompleted) fail('Unexpected second confirm');
        confirming.complete();
        await continueConfirm.future;
        return ok(session);
      });

      final operation = service.recover('synthetic-original');
      await preparing.future;
      final rejected = throwsA(isA<SyncFailure>());
      expect(
        () => service.configureEndpoint('https://other.example.test'),
        rejected,
      );
      await expectLater(service.recover('synthetic-original'), rejected);
      await expectLater(service.login(), rejected);
      await expectLater(service.register(), rejected);
      await expectLater(service.detachHistory(), rejected);
      expect(vault.writes, 0);
      continuePrepare.complete();
      await confirming.future;
      expect(vault.writes, 1);
      await expectLater(service.resumeRecovery(), rejected);
      await expectLater(service.acknowledgeRecoveryKey(), rejected);
      await expectLater(service.signOut(), rejected);
      continueConfirm.complete();
      await operation;
      expect(paths, [prepare, confirm]);
      expect(vault.writes, 2);
      expect(service.signedIn, isTrue);
      expect(service.pendingRecoveryKey != null, isTrue);
      await service.acknowledgeRecoveryKey();
      expect(service.pendingRecoveryKey == null, isTrue);
    },
  );
}
