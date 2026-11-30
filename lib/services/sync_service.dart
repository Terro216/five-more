import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:passkeys/authenticator.dart';
import 'package:passkeys/types.dart';

import '../l10n/strings.dart';
import 'local_database.dart';
import 'native_extras.dart';

class SyncFailure implements Exception {
  const SyncFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Network operations never participate in native scheduling or dismissal.
class SyncService extends ChangeNotifier {
  SyncService({
    FlutterSecureStorage? secureStorage,
    http.Client Function()? clientFactory,
    DateTime Function()? now,
  }) : _secure = secureStorage ?? const FlutterSecureStorage(),
       _clientFactory = clientFactory ?? http.Client.new,
       _now = now ?? DateTime.now;
  static final instance = SyncService();
  final FlutterSecureStorage _secure;
  final http.Client Function() _clientFactory;
  final DateTime Function() _now;
  final _historyCache = <String, _HistoryCacheEntry>{};
  final _historyRequests = <String, Future<Map<String, dynamic>>>{};
  int _historyEpoch = 0;

  void invalidateHistoryCache() {
    _historyEpoch++;
    _historyCache.clear();
  }

  Future<Map<String, dynamic>> _archive(String path) async {
    if (!enabled || !signedIn) {
      throw SyncFailure(appStrings.turnOnHistorySync);
    }
    final db = LocalDatabase.instance;
    final revision = db.historyRevision;
    final epoch = _historyEpoch, generation = _generation;
    final key = '$endpoint:$accountId:$sessionId:$path';
    final cached = _historyCache[key];
    if (cached != null &&
        identical(cached.database, db) &&
        cached.revision == revision &&
        _now().isBefore(cached.expires)) {
      return jsonDecode(cached.data) as Map<String, dynamic>;
    }
    final requestKey = '$key:$revision:$epoch:$generation';
    final pending = _historyRequests[requestKey];
    if (pending != null) return pending;
    final request = () async {
      final data = await _json('GET', path);
      if (enabled &&
          epoch == _historyEpoch &&
          generation == _generation &&
          identical(db, LocalDatabase.instance) &&
          db.historyRevision == revision) {
        _historyCache.remove(key);
        while (_historyCache.length >= 8) {
          _historyCache.remove(_historyCache.keys.first);
        }
        _historyCache[key] = _HistoryCacheEntry(
          jsonEncode(data),
          _now().add(const Duration(minutes: 5)),
          db,
          revision,
        );
      }
      return data;
    }();
    _historyRequests[requestKey] = request;
    try {
      return await request;
    } finally {
      _historyRequests.remove(requestKey);
    }
  }

  static const defaultEndpoint = String.fromEnvironment('FIVE_MORE_SYNC_URL');
  String endpoint = defaultEndpoint;
  String? accountId, sessionId, _token, pendingRecoveryKey;
  bool enabled = false,
      journalEnabled = false,
      journalSupported = false,
      audioEnabled = false,
      audioAllowed = false,
      busy = false,
      ready = false;
  bool _ringing = true, _foreground = true;
  int _generation = 0;
  Timer? _timer;
  Completer<void>? _foregroundSignal;
  final _activeClients = <http.Client>{};
  void _cancelRequests() {
    for (final client in _activeClients.toList()) {
      client.close();
    }
  }

  DateTime? lastSynced;
  String? error;
  List<Map<String, dynamic>> sessions = [], conflicts = [];
  bool get signedIn => _token != null;

  Future<void> load({bool startPolling = true}) async {
    invalidateHistoryCache();
    if (kIsWeb) {
      ready = true;
      return;
    }
    try {
      final saved = await _secure.read(key: 'five_more_sync_session');
      if (saved != null) {
        final data = jsonDecode(saved) as Map<String, dynamic>;
        endpoint = data['endpoint'] as String;
        _token = data['token'] as String;
        accountId = data['accountId'] as String;
        sessionId = data['sessionId'] as String;
        pendingRecoveryKey = data['recoveryKey'] as String?;
      }
      final settings = await LocalDatabase.instance.setting('sync') ?? {};
      enabled = settings['enabled'] == true;
      journalEnabled = settings['journalEnabled'] == true;
      audioEnabled = settings['audioEnabled'] == true;
      lastSynced = settings['lastSynced'] is int
          ? DateTime.fromMillisecondsSinceEpoch(settings['lastSynced'] as int)
          : null;
    } catch (_) {
      error = appStrings.syncUnavailableLocalAlarmsAvailable;
    }
    ready = true;
    if (startPolling) {
      _timer = Timer.periodic(
        const Duration(minutes: 1),
        (_) => unawaited(sync()),
      );
      unawaited(sync());
    }
    notifyListeners();
  }

  void setAlarmRinging(bool ringing) {
    if (_ringing == ringing) return;
    _ringing = ringing;
    if (ringing) {
      _generation++;
      _cancelRequests();
    } else {
      unawaited(sync());
    }
  }

  void setForeground(bool value) {
    _foreground = value;
    if (value) {
      _foregroundSignal?.complete();
      _foregroundSignal = null;
    } else {
      _foregroundSignal ??= Completer<void>();
    }
    if (!value) {
      _generation++;
      _cancelRequests();
    } else {
      unawaited(sync());
    }
  }

  Future<void> _afterCredentialPrompt() async {
    if (!_foreground) {
      await _foregroundSignal?.future.timeout(const Duration(seconds: 30));
    }
    if (_ringing) {
      throw SyncFailure(appStrings.dismissBeforeSignIn);
    }
  }

  void configureEndpoint(String value) {
    if (signedIn) throw SyncFailure(appStrings.signOutOfYourAccountFirst);
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      throw SyncFailure(appStrings.invalidServerAddress);
    }
    endpoint = uri.origin;
  }

  Future<http.Response> _request(
    String method,
    String path, {
    Object? data,
    Uint8List? bytes,
    bool authenticated = true,
  }) async {
    if (_ringing || !_foreground) {
      throw SyncFailure(appStrings.syncWillResumeAfterTheAlarm);
    }
    if (!endpoint.startsWith('https://')) {
      throw SyncFailure(appStrings.enterTheHttpsServerAddressFirst);
    }
    final client = _clientFactory();
    _activeClients.add(client);
    final generation = _generation;
    try {
      final request = http.Request(method, Uri.parse('$endpoint$path'))
        ..followRedirects = false;
      if (authenticated) {
        if (_token == null) throw SyncFailure(appStrings.signInToYourAccount);
        request.headers['Authorization'] = 'Bearer $_token';
      }
      if (bytes != null) {
        request.headers['Content-Type'] = 'audio/mp4';
        request.bodyBytes = bytes;
      } else if (data != null) {
        request.headers['Content-Type'] = 'application/json';
        request.body = jsonEncode(data);
      }
      final stream = await client
          .send(request)
          .timeout(const Duration(seconds: 30));
      Future<Uint8List> boundedBody() async {
        final builder = BytesBuilder(copy: false);
        final limit = path.startsWith('/v1/audio/') ? 20000000 : 24000000;
        await for (final chunk in stream.stream) {
          if (builder.length + chunk.length > limit) {
            throw SyncFailure(appStrings.theServerResponseIsTooLarge);
          }
          if (generation != _generation) {
            throw SyncFailure(appStrings.syncPaused);
          }
          builder.add(chunk);
        }
        return builder.takeBytes();
      }

      final response = http.Response.bytes(
        await boundedBody().timeout(const Duration(seconds: 45)),
        stream.statusCode,
        headers: stream.headers,
      );
      if (generation != _generation || _ringing) {
        throw SyncFailure(appStrings.syncPaused);
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        if (response.statusCode == 401) {
          throw SyncFailure(appStrings.yourSessionHasEndedSignInAgain);
        }
        if (response.statusCode == 403 &&
            response.body.contains('fresh_sign_in_required')) {
          throw SyncFailure(appStrings.recentPasskeyRequired);
        }
        if (response.statusCode == 403) {
          throw SyncFailure(appStrings.theServerDidntAllowThisAction);
        }
        if (response.statusCode == 413) {
          throw SyncFailure(appStrings.storageOrRecordingSizeLimitReached);
        }
        if (response.statusCode == 429) {
          throw SyncFailure(appStrings.syncRateLimit);
        }
        throw SyncFailure(appStrings.serverRejectedChanges);
      }
      return response;
    } finally {
      client.close();
      _activeClients.remove(client);
    }
  }

  Future<Map<String, dynamic>> _json(
    String method,
    String path, {
    Object? data,
    bool authenticated = true,
  }) async => jsonDecode(
    (await _request(
      method,
      path,
      data: data,
      authenticated: authenticated,
    )).body,
  ) as Map<String, dynamic>;

  Future<void> _acceptSession(Map<String, dynamic> value) async {
    final bound = await LocalDatabase.instance.setting('sync_binding');
    if (bound != null &&
        (bound['accountId'] != value['accountId'] ||
            bound['endpoint'] != endpoint)) {
      throw SyncFailure(appStrings.localHistoryAccountMismatch);
    }
    await _secure.write(
      key: 'five_more_sync_session',
      value: jsonEncode({
        'endpoint': endpoint,
        'token': value['token'],
        'accountId': value['accountId'],
        'sessionId': value['sessionId'],
        'recoveryKey': value['recoveryKey'],
      }),
    );
    invalidateHistoryCache();
    accountId = value['accountId'] as String;
    sessionId = value['sessionId'] as String;
    _token = value['token'] as String;
    audioAllowed = value['audioAllowed'] == true;
    pendingRecoveryKey = value['recoveryKey'] as String?;
    await LocalDatabase.instance.setSetting('sync_binding', {
      'accountId': accountId,
      'endpoint': endpoint,
    });
    enabled = true;
    await _saveSettings();
    notifyListeners();
  }

  Future<String?> register({bool addPasskey = false}) async {
    if (!addPasskey &&
        await LocalDatabase.instance.setting('sync_binding') != null) {
      throw SyncFailure(appStrings.historyAlreadyLinked);
    }
    final options = await _json(
      'POST',
      '/v1/auth/register/options',
      authenticated: addPasskey,
    );
    final response = await PasskeyAuthenticator().register(
      RegisterRequestType.fromJson(
        Map<String, dynamic>.from(options['options'] as Map),
      ),
    );
    await _afterCredentialPrompt();
    final result = await _json(
      'POST',
      '/v1/auth/register/verify',
      authenticated: addPasskey,
      data: {
        'challengeId': options['challengeId'],
        'credential': response.toJson(),
        'deviceName': defaultTargetPlatform.name,
      },
    );
    if (!addPasskey) await _acceptSession(result);
    return result['recoveryKey'] as String?;
  }

  Future<String?> _boundAccount() async {
    final binding = await LocalDatabase.instance.setting('sync_binding');
    if (binding != null && binding['endpoint'] != endpoint) {
      throw SyncFailure(appStrings.historyServerMismatch);
    }
    return binding?['accountId'] as String?;
  }

  Future<void> login() async {
    final expectedAccount = await _boundAccount();
    final options = await _json(
      'POST',
      '/v1/auth/login/options',
      authenticated: false,
    );
    final response = await PasskeyAuthenticator().authenticate(
      AuthenticateRequestType.fromJson(
        Map<String, dynamic>.from(options['options'] as Map),
      ),
    );
    await _afterCredentialPrompt();
    await _acceptSession(
      await _json(
        'POST',
        '/v1/auth/login/verify',
        authenticated: false,
        data: {
          'challengeId': options['challengeId'],
          'credential': response.toJson(),
          'expectedAccountId': expectedAccount,
          'deviceName': defaultTargetPlatform.name,
        },
      ),
    );
  }

  Future<String> recover(String recoveryKey) async {
    final expectedAccount = await _boundAccount();
    final result = await _json(
      'POST',
      '/v1/auth/recover',
      authenticated: false,
      data: {
        'recoveryKey': recoveryKey.trim(),
        'expectedAccountId': expectedAccount,
        'deviceName': defaultTargetPlatform.name,
      },
    );
    await _acceptSession(result);
    return result['recoveryKey'] as String;
  }

  Future<void> acknowledgeRecoveryKey() async {
    if (!signedIn) return;
    await _secure.write(
      key: 'five_more_sync_session',
      value: jsonEncode({
        'endpoint': endpoint,
        'token': _token,
        'accountId': accountId,
        'sessionId': sessionId,
      }),
    );
    pendingRecoveryKey = null;
    notifyListeners();
  }

  Future<void> refreshAccount() async {
    final value = await _json('GET', '/v1/account');
    journalSupported = value['journalSupported'] == true;
    audioAllowed = value['audioAllowed'] == true;
    sessions = (value['sessions'] as List)
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
    if (!audioAllowed) audioEnabled = false;
    notifyListeners();
  }

  Future<void> revokeSession(String id) async {
    await _json('DELETE', '/v1/sessions/$id');
    if (id == sessionId) {
      await signOut();
    } else {
      await refreshAccount();
    }
  }

  Future<void> signOut() async {
    invalidateHistoryCache();
    _generation++;
    _cancelRequests();
    enabled = false;
    audioEnabled = false;
    journalEnabled = false;
    journalSupported = false;
    if (signedIn) {
      try {
        await _json('DELETE', '/v1/sessions/$sessionId');
      } catch (_) {
        /* Local logout also works offline. */
      }
    }
    await _secure.delete(key: 'five_more_sync_session');
    _token = null;
    pendingRecoveryKey = null;
    accountId = null;
    sessionId = null;
    sessions = [];
    await _saveSettings();
    notifyListeners();
  }

  Future<void> deleteAccount() async {
    _generation++;
    _cancelRequests();
    final wasEnabled = enabled;
    enabled = false;
    try {
      await _json('DELETE', '/v1/account');
    } catch (_) {
      enabled = wasEnabled;
      rethrow;
    }
    await signOut();
    final db = await LocalDatabase.instance.database;
    await db.transaction((txn) async {
      await txn.delete(
        'settings',
        where: 'key IN (?, ?, ?, ?, ?)',
        whereArgs: [
          'sync_binding',
          'sync_cursor',
          'journal_cursor',
          'uploaded_audio',
          'history_summary',
        ],
      );
      await txn.update('records', {'revision': 0, 'dirty': 1});
    });
    lastSynced = null;
    await _saveSettings();
    notifyListeners();
  }

  Future<void> setEnabled(bool value) async {
    if (enabled != value) invalidateHistoryCache();
    enabled = value;
    if (!value) {
      _generation++;
      _cancelRequests();
    }
    await _saveSettings();
    notifyListeners();
    if (value) unawaited(sync());
  }

  Future<void> setAudioEnabled(bool value) async {
    if (value && !audioAllowed) {
      throw SyncFailure(appStrings.audioUploadsAreUnavailableForThisAccount);
    }
    audioEnabled = value;
    if (!value) {
      _generation++;
      _cancelRequests();
    }
    await _saveSettings();
    notifyListeners();
    if (value) unawaited(sync());
  }

  Future<void> setJournalEnabled(bool value) async {
    if (value == journalEnabled) return;
    final previous = journalEnabled;
    _generation++;
    _cancelRequests();
    journalEnabled = value;
    try {
      await _saveSettings();
      if (!value) {
        conflicts.removeWhere((record) => record['kind'] == 'journal');
      }
    } catch (_) {
      journalEnabled = previous;
      rethrow;
    } finally {
      notifyListeners();
    }
    if (value) unawaited(sync());
  }

  Future<void> _saveSettings() => LocalDatabase.instance.setSetting('sync', {
    'enabled': enabled,
    'journalEnabled': journalEnabled,
    'audioEnabled': audioEnabled,
    'lastSynced': lastSynced?.millisecondsSinceEpoch,
  });

  Future<void> sync() async {
    if (!ready ||
        kIsWeb ||
        !enabled ||
        !signedIn ||
        busy ||
        _ringing ||
        !_foreground) {
      return;
    }
    busy = true;
    error = null;
    notifyListeners();
    final generation = _generation;
    final db = LocalDatabase.instance;
    bool active() =>
        generation == _generation && enabled && !_ringing && _foreground;
    try {
      await refreshAccount();
      var cursorData = await db.setting('sync_cursor');
      if (cursorData == null) {
        final bootstrap = await _json('GET', '/v1/bootstrap');
        if (!active()) return;
        for (final raw in bootstrap['records'] as List) {
          await db.receive(Map<String, dynamic>.from(raw as Map));
        }
        cursorData = {'cursor': bootstrap['cursor']};
        await db.setSetting('sync_cursor', cursorData);
      }
      conflicts = [];
      while (active()) {
        final pending = await db.pending(
          audio: audioAllowed && audioEnabled,
          journal: journalEnabled && journalSupported,
        );
        if (pending.isEmpty) break;
        if (!active()) return;
        final records = <Map<String, Object?>>[];
        var bytes = 14; // JSON envelope, brackets and separators.
        for (final row in pending) {
          final record = {
            'kind': row['kind'],
            'id': row['id'],
            'data': jsonDecode(row['data'] as String),
            'revision': row['revision'],
            'deleted': row['deleted'] == 1,
          };
          final size = utf8.encode(jsonEncode(record)).length + 1;
          if (records.isNotEmpty && bytes + size > 512000) break;
          records.add(record);
          bytes += size;
        }
        final result = await _json(
          'POST',
          '/v1/sync',
          data: {'records': records},
        );
        if (!active()) return;
        if ((result['accepted'] as List).isNotEmpty) invalidateHistoryCache();
        for (final ack in result['accepted'] as List) {
          final sent = pending.firstWhere(
            (row) => row['kind'] == ack['kind'] && row['id'] == ack['id'],
          );
          await db.acknowledge(sent, ack['revision'] as int);
        }
        conflicts.addAll(
          (result['conflicts'] as List).map(
            (e) => Map<String, dynamic>.from(e as Map),
          ),
        );
        if (conflicts.isNotEmpty) {
          error = appStrings.syncConflictHint;
          break;
        }
      }
      Future<void> pullChanges(
        String cursorKey,
        int cursor, {
        bool journal = false,
      }) async {
        while (active()) {
          final page = await _json(
            'GET',
            '/v1/changes?cursor=$cursor${journal ? '&journal_only=true' : ''}',
          );
          if (!active()) return;
          for (final raw in page['records'] as List) {
            if (!active()) return;
            await db.receive(Map<String, dynamic>.from(raw as Map));
          }
          cursor = page['cursor'] as int;
          await db.setSetting(cursorKey, {'cursor': cursor});
          if (page['more'] != true) break;
        }
      }

      await pullChanges('sync_cursor', cursorData['cursor'] as int);
      if (active() && journalEnabled && journalSupported) {
        final saved = await db.setting('journal_cursor');
        await pullChanges(
          'journal_cursor',
          saved?['cursor'] as int? ?? 0,
          journal: true,
        );
      }
      if (audioAllowed && audioEnabled && active()) {
        final uploaded = await db.setting('uploaded_audio') ?? {};
        for (final note in await db.records('note')) {
          if (!active() || !audioEnabled) return;
          final id = note['file'] as String;
          if (uploaded[id] == true) continue;
          // Downloaded notes are already present on the server. Try local data
          // only for this device's files; no recording is opened while ringing.
          Uint8List? bytes;
          try {
            bytes = await NativeExtras.call<Uint8List>('readNote', {
              'file': id,
            });
          } catch (_) {
            continue;
          }
          if (bytes == null) continue;
          await _request('PUT', '/v1/audio/$id', bytes: bytes);
          if (!active()) return;
          uploaded[id] = true;
          await db.setSetting('uploaded_audio', uploaded);
        }
      }
      if (active() && conflicts.isEmpty) {
        if (journalEnabled && !journalSupported) {
          error = appStrings.journalServerUpdate;
          return;
        }
        lastSynced = DateTime.now();
        await _saveSettings();
      }
    } catch (e) {
      if (active()) {
        error = e is SyncFailure ? e.message : appStrings.syncOfflineRetry;
      }
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> resolveConflicts({required bool keepLocal}) async {
    final db = LocalDatabase.instance;
    for (final record in conflicts) {
      final database = await db.database;
      await database.update(
        'records',
        {
          'revision': record['revision'],
          if (!keepLocal || record['kind'] == 'event') 'dirty': 0,
        },
        where: 'kind = ? AND id = ?',
        whereArgs: [record['kind'], record['id']],
      );
      if (!keepLocal || record['kind'] == 'event') await db.receive(record);
    }
    conflicts = [];
    error = null;
    await sync();
  }

  Future<Map<String, dynamic>> summary(DateTime from, DateTime until) async {
    String? zone;
    try {
      zone = await NativeExtras.call<String>('timeZone');
    } catch (_) {}
    return _archive(
      '/v1/summary?start=${from.millisecondsSinceEpoch}&end=${until.millisecondsSinceEpoch}&offset_minutes=${until.timeZoneOffset.inMinutes}${zone == null ? '' : '&time_zone=${Uri.encodeQueryComponent(zone)}'}',
    );
  }

  Future<Map<String, dynamic>> history(
    DateTime from,
    DateTime until, {
    int? beforeAt,
    String? beforeId,
  }) => _archive(
    '/v1/history?start=${from.millisecondsSinceEpoch}&end=${until.millisecondsSinceEpoch}${beforeAt == null ? '' : '&before_at=$beforeAt&before_id=${Uri.encodeQueryComponent(beforeId!)}'}',
  );
  Future<void> downloadNote(String id) async {
    if (!enabled || !audioEnabled || !audioAllowed) {
      throw SyncFailure(appStrings.turnOnAudioSync);
    }
    final response = await _request('GET', '/v1/audio/$id');
    await NativeExtras.call<void>('writeNote', {
      'file': id,
      'bytes': response.bodyBytes,
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _cancelRequests();
    super.dispose();
  }
}

class _HistoryCacheEntry {
  const _HistoryCacheEntry(
    this.data,
    this.expires,
    this.database,
    this.revision,
  );
  final String data;
  final DateTime expires;
  final LocalDatabase database;
  final int revision;
}
