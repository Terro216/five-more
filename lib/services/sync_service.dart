import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:passkeys/authenticator.dart';
import 'package:passkeys/types.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/strings.dart';
import 'local_database.dart';
import 'native_extras.dart';

class SyncFailure implements Exception {
  const SyncFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

typedef SyncConflict = ({
  Map<String, Object?> local,
  Map<String, dynamic> remote,
});

enum AudioSyncState { pending, uploaded, unavailable, deleting }

class _ExpiredAttempt implements Exception {}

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
  int get historyEpoch => _historyEpoch;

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
  static const _sessionKey = 'five_more_sync_session';
  // Only a veto, never an authorization. A failed SQLite write must not
  // resurrect a withdrawn permission when the phone restarts.
  static const _pendingWithdrawal = 'five_more.sync.pending_withdrawal';
  bool _loadFailed = false;
  bool get loadFailed => _loadFailed;
  String _endpoint = defaultEndpoint;
  String get endpoint => _endpoint;
  String? accountId, sessionId, _token, pendingRecoveryKey;
  Map<String, dynamic>? _recovery;
  bool get recoveryInProgress => _recovery != null;
  bool historyBound = false, sessionExpired = false;
  String _restoreGeneration = '';
  Set<String>? _serverAudio;
  final audioStates = <String, ({DateTime at, AudioSyncState state})>{};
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
  List<Map<String, dynamic>> sessions = [];
  List<SyncConflict> conflicts = [];
  bool get signedIn => _token != null;

  // A settings screen can close and reopen while a request is still in flight.
  // Keep the origin and the single secure-storage slot owned by one operation
  // until its final write. Never queue a second rotation with a stale key.
  bool _changingIdentity = false;
  Future<T> _withIdentityLock<T>(
    Future<T> Function() action, {
    bool loading = false,
  }) async {
    if (_loadFailed && !loading) {
      throw SyncFailure(appStrings.syncUnavailableLocalAlarmsAvailable);
    }
    if (_changingIdentity) throw SyncFailure(appStrings.syncing);
    _changingIdentity = true;
    try {
      return await action();
    } finally {
      _changingIdentity = false;
    }
  }

  Future<void> load({bool startPolling = true}) =>
      _withIdentityLock(() => _load(startPolling), loading: true);

  Future<void> _load(bool startPolling) async {
    invalidateHistoryCache();
    _timer?.cancel();
    ready = false;
    error = null;
    if (kIsWeb) {
      ready = true;
      return;
    }
    try {
      final binding = await LocalDatabase.instance.setting('sync_binding');
      historyBound = binding != null;
      if (binding != null) _endpoint = binding['endpoint'] as String;
      final saved = await _secure.read(key: _sessionKey);
      if (saved != null) {
        final data = jsonDecode(saved) as Map<String, dynamic>;
        if (binding != null &&
            (data['endpoint'] != binding['endpoint'] ||
                data['accountId'] != binding['accountId'])) {
          throw SyncFailure(appStrings.localHistoryAccountMismatch);
        }
        _endpoint = data['endpoint'] as String;
        if (data['recovering'] == true) {
          _recovery = data;
        } else {
          accountId = data['accountId'] as String;
          sessionId = data['sessionId'] as String;
          pendingRecoveryKey = data['recoveryKey'] as String?;
          _token = data['token'] as String;
        }
      }
      final settings = await LocalDatabase.instance.setting('sync') ?? {};
      enabled = settings['enabled'] == true;
      journalEnabled = settings['journalEnabled'] == true;
      audioEnabled = settings['audioEnabled'] == true;
      lastSynced = settings['lastSynced'] is int
          ? DateTime.fromMillisecondsSinceEpoch(settings['lastSynced'] as int)
          : null;
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_pendingWithdrawal) == true) {
        enabled = audioEnabled = journalEnabled = false;
        await _saveSettings();
        if (!await prefs.remove(_pendingWithdrawal)) {
          throw StateError('Pending consent change could not be cleared');
        }
      }
    } catch (_) {
      // An unreadable vault might hold the only replacement key after a
      // committed confirmation. Keep that slot intact until it can be read.
      _loadFailed = true;
      enabled = audioEnabled = journalEnabled = false;
      error = appStrings.syncUnavailableLocalAlarmsAvailable;
      notifyListeners();
      return;
    }
    _loadFailed = false;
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
    if (_loadFailed) {
      throw SyncFailure(appStrings.syncUnavailableLocalAlarmsAvailable);
    }
    if (_changingIdentity) throw SyncFailure(appStrings.syncing);
    if (signedIn || recoveryInProgress) {
      throw SyncFailure(appStrings.signOutOfYourAccountFirst);
    }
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
    _endpoint = uri.origin;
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
        if (path == '/v1/auth/recover/prepare' && response.statusCode == 404) {
          throw SyncFailure(appStrings.syncRecoveryNeedsUpdate);
        }
        if (path == '/v1/auth/recover/confirm') {
          if (response.statusCode == 410 &&
              response.body.contains('recovery_expired')) {
            throw _ExpiredAttempt();
          }
          if (response.statusCode == 409 &&
              response.body.contains('recovery_session_expired')) {
            // The new key is active, but the replacement session has expired
            // or was explicitly revoked. Never rotate again automatically.
            pendingRecoveryKey = _recovery?['recoveryKey'] as String?;
            notifyListeners();
            throw SyncFailure(appStrings.syncRecoverySessionExpired);
          }
        }
        if (response.statusCode == 401) {
          if (!authenticated) {
            throw SyncFailure(appStrings.accountRecoveryError);
          }
          if (method != 'DELETE' && signedIn) {
            sessionExpired = true;
            notifyListeners();
          }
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
      key: _sessionKey,
      value: jsonEncode({
        'endpoint': endpoint,
        'token': value['token'],
        'accountId': value['accountId'],
        'sessionId': value['sessionId'],
        'recoveryKey': value['recoveryKey'],
      }),
    );
    invalidateHistoryCache();
    _recovery = null;
    sessionExpired = false;
    accountId = value['accountId'] as String;
    sessionId = value['sessionId'] as String;
    _token = value['token'] as String;
    audioAllowed = value['audioAllowed'] == true;
    pendingRecoveryKey = value['recoveryKey'] as String?;
    await LocalDatabase.instance.setSetting('sync_binding', {
      'accountId': accountId,
      'endpoint': endpoint,
    });
    historyBound = true;
    enabled = true;
    await _saveSettings();
    notifyListeners();
  }

  Future<String?> register({bool addPasskey = false}) =>
      _withIdentityLock(() => _register(addPasskey));

  Future<String?> _register(bool addPasskey) async {
    if (recoveryInProgress) throw SyncFailure(appStrings.syncResumeRecovery);
    if (!addPasskey && signedIn) {
      throw SyncFailure(appStrings.signOutOfYourAccountFirst);
    }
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

  Future<void> login() => _withIdentityLock(_login);

  Future<void> _login() async {
    if (recoveryInProgress) throw SyncFailure(appStrings.syncResumeRecovery);
    if (signedIn) throw SyncFailure(appStrings.signOutOfYourAccountFirst);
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

  Future<String> recover(String recoveryKey) =>
      _withIdentityLock(() => _recover(recoveryKey));

  Future<String> _recover(String recoveryKey) async {
    if (signedIn) throw SyncFailure(appStrings.signOutOfYourAccountFirst);
    if (recoveryInProgress) throw SyncFailure(appStrings.syncResumeRecovery);
    final expectedAccount = await _boundAccount();
    final result = await _json(
      'POST',
      '/v1/auth/recover/prepare',
      authenticated: false,
      data: {
        'recoveryKey': recoveryKey.trim(),
        'expectedAccountId': expectedAccount,
        'deviceName': defaultTargetPlatform.name,
      },
    );
    if (expectedAccount != null && result['accountId'] != expectedAccount) {
      throw SyncFailure(appStrings.localHistoryAccountMismatch);
    }
    final attempt = <String, dynamic>{
      'endpoint': endpoint,
      'recovering': true,
      'accountId': result['accountId'] as String,
      'token': result['token'] as String,
      'recoveryKey': result['recoveryKey'] as String,
    };
    // Nothing is revoked until both successor secrets survive process death.
    await _secure.write(key: _sessionKey, value: jsonEncode(attempt));
    _recovery = attempt;
    notifyListeners();
    return _resumeRecovery();
  }

  Future<String> resumeRecovery() => _withIdentityLock(_resumeRecovery);

  Future<String> _resumeRecovery() async {
    final attempt = _recovery;
    if (attempt == null || attempt['endpoint'] != endpoint || signedIn) {
      throw SyncFailure(appStrings.accountRecoveryError);
    }
    final expected = await _boundAccount();
    if (expected != null && expected != attempt['accountId']) {
      throw SyncFailure(appStrings.localHistoryAccountMismatch);
    }
    try {
      final result = await _json(
        'POST',
        '/v1/auth/recover/confirm',
        authenticated: false,
        data: {
          'token': attempt['token'],
          'recoveryKey': attempt['recoveryKey'],
          'accountId': attempt['accountId'],
          'deviceName': defaultTargetPlatform.name,
        },
      );
      if (result['accountId'] != attempt['accountId'] ||
          result['token'] != attempt['token']) {
        throw SyncFailure(appStrings.localHistoryAccountMismatch);
      }
      await _acceptSession({...result, 'recoveryKey': attempt['recoveryKey']});
      return attempt['recoveryKey'] as String;
    } on _ExpiredAttempt {
      await _clearAttempt();
      throw SyncFailure(appStrings.syncRecoveryExpired);
    }
  }

  Future<void> _clearAttempt() async {
    await _secure.delete(key: _sessionKey);
    _recovery = null;
    pendingRecoveryKey = null;
    notifyListeners();
  }

  Future<void> acknowledgeRecoveryKey() =>
      _withIdentityLock(_acknowledgeRecoveryKey);

  Future<void> _acknowledgeRecoveryKey() async {
    if (recoveryInProgress && pendingRecoveryKey != null) {
      await _clearAttempt();
      return;
    }
    if (!signedIn) return;
    await _secure.write(
      key: _sessionKey,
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
    final value = await _json(
      'GET',
      enabled && audioEnabled ? '/v1/account?audio=true' : '/v1/account',
    );
    if (value['accountId'] != null && value['accountId'] != accountId) {
      throw SyncFailure(appStrings.localHistoryAccountMismatch);
    }
    _restoreGeneration = value['restoreGeneration'] as String? ?? '';
    _serverAudio = (value['audioFiles'] as List?)?.cast<String>().toSet();
    journalSupported = value['journalSupported'] == true;
    audioAllowed = value['audioAllowed'] == true;
    sessions = (value['sessions'] as List)
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
    if (!audioAllowed && audioEnabled) {
      audioEnabled = false;
      audioStates.clear();
      await _saveSettings();
    }
    notifyListeners();
  }

  Future<void> revokeSession(String id) async {
    if (id == sessionId) {
      await signOut();
    } else {
      await _json('DELETE', '/v1/sessions/$id');
      await refreshAccount();
    }
  }

  Future<void> signOut() => _withIdentityLock(_signOut);

  Future<void> _signOut() async {
    if (recoveryInProgress) throw SyncFailure(appStrings.syncResumeRecovery);
    if (pendingRecoveryKey != null) {
      throw SyncFailure(appStrings.syncSaveBeforeLogout);
    }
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
    await _secure.delete(key: _sessionKey);
    _token = null;
    pendingRecoveryKey = null;
    accountId = null;
    sessionId = null;
    sessions = [];
    sessionExpired = false;
    audioAllowed = false;
    _serverAudio = null;
    audioStates.clear();
    conflicts = [];
    error = null;
    await _saveSettings();
    notifyListeners();
  }

  Future<void> deleteAccount() => _withIdentityLock(_deleteAccount);

  Future<void> _deleteAccount() async {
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
    // The owner confirmed permanent deletion and the server acknowledged it.
    // The saved recovery key cannot be used for a deleted account.
    pendingRecoveryKey = null;
    await _signOut();
    await _detachHistory();
  }

  /// Requires an explicit decision. Earlier history is retained locally, with
  /// its rows excluded permanently from the next account's sync and audio.
  Future<void> detachHistory() => _withIdentityLock(_detachHistory);

  Future<void> _detachHistory() async {
    if (signedIn || recoveryInProgress || busy) {
      throw SyncFailure(appStrings.signOutOfYourAccountFirst);
    }
    final database = LocalDatabase.instance;
    final db = await database.database;
    await db.transaction((txn) async {
      await txn.delete(
        'settings',
        where: 'key IN (?, ?, ?, ?, ?, ?)',
        whereArgs: [
          'sync_binding',
          'sync_cursor',
          'journal_cursor',
          'uploaded_audio',
          'history_summary',
          'sync_generation',
        ],
      );
      await database.detachHistory(txn);
    });
    invalidateHistoryCache();
    historyBound = false;
    _restoreGeneration = '';
    audioEnabled = false;
    journalEnabled = false;
    enabled = false;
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
      audioStates.clear();
      conflicts.clear();
    }
    try {
      await _saveConsent(value);
    } catch (_) {
      enabled = false;
      rethrow;
    } finally {
      notifyListeners();
    }
    if (value) unawaited(sync());
  }

  Future<void> setAudioEnabled(bool value) async {
    if (value && (!audioAllowed || !enabled || !signedIn)) {
      throw SyncFailure(appStrings.audioUploadsAreUnavailableForThisAccount);
    }
    audioEnabled = value;
    if (!value) {
      _generation++;
      _cancelRequests();
      audioStates.clear();
      _serverAudio = null;
    }
    try {
      await _saveConsent(value);
    } catch (_) {
      audioEnabled = false;
      rethrow;
    } finally {
      notifyListeners();
    }
    if (value) unawaited(sync());
  }

  Future<void> setJournalEnabled(bool value) async {
    if (value == journalEnabled) return;
    final previous = journalEnabled;
    _generation++;
    _cancelRequests();
    journalEnabled = value;
    try {
      await _saveConsent(value);
      if (!value) {
        conflicts.removeWhere((record) => record.remote['kind'] == 'journal');
      }
    } catch (_) {
      if (value) journalEnabled = previous;
      rethrow;
    } finally {
      notifyListeners();
    }
    if (value) unawaited(sync());
  }

  Future<void> _saveConsent(bool value) async {
    try {
      await _saveSettings();
    } catch (_) {
      if (!value) {
        enabled = audioEnabled = journalEnabled = false;
        ready = false;
        _loadFailed = true;
        error = appStrings.syncUnavailableLocalAlarmsAvailable;
        final prefs = await SharedPreferences.getInstance();
        if (!await prefs.setBool(_pendingWithdrawal, true)) {
          throw SyncFailure(appStrings.syncUnavailableLocalAlarmsAvailable);
        }
      }
      rethrow;
    }
  }

  Future<void> _saveSettings() => LocalDatabase.instance.setSetting('sync', {
    'enabled': enabled,
    'journalEnabled': journalEnabled,
    'audioEnabled': audioEnabled,
    'lastSynced': lastSynced?.millisecondsSinceEpoch,
  });

  Future<void> _reconcileRestore(
    LocalDatabase db,
    bool Function() active,
  ) async {
    final previous = (await db.setting('sync_generation'))?['value'] ?? '';
    if (!active() || previous == _restoreGeneration) return;
    if (_restoreGeneration.isEmpty) {
      throw SyncFailure(appStrings.syncArchiveNeedsUpdate);
    }
    final live = await db.database;
    await live.transaction((txn) async {
      if (!active()) return;
      // The server compares payloads before revisions. Replaying a known row
      // is idempotent, a different row becomes an explicit conflict. Preserve
      // pending recording deletions even when audio uploads are disabled.
      await txn.execute(
        "UPDATE records SET dirty=1, revision=CASE WHEN kind='note' AND deleted=1 THEN revision ELSE 0 END WHERE revision>0",
      );
      await txn.execute(
        "DELETE FROM settings WHERE key IN ('sync_cursor','journal_cursor','uploaded_audio','history_summary')",
      );
      await txn.rawInsert(
        'INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)',
        [
          'sync_generation',
          jsonEncode({'value': _restoreGeneration}),
        ],
      );
    });
    invalidateHistoryCache();
    lastSynced = null;
    await _saveSettings();
  }

  Future<void> sync() async {
    if (!ready ||
        kIsWeb ||
        !enabled ||
        !signedIn ||
        sessionExpired ||
        busy ||
        _ringing ||
        !_foreground) {
      return;
    }
    busy = true;
    error = null;
    notifyListeners();
    final generation = _generation, session = sessionId;
    final db = LocalDatabase.instance;
    bool active() =>
        generation == _generation &&
        enabled &&
        !_ringing &&
        _foreground &&
        signedIn &&
        session == sessionId &&
        !sessionExpired;
    try {
      final bound = await _boundAccount();
      if (!active()) return;
      if (bound != null && bound != accountId) {
        throw SyncFailure(appStrings.localHistoryAccountMismatch);
      }
      await refreshAccount();
      if (!active()) return;
      await _reconcileRestore(db, active);
      var cursorData = await db.setting('sync_cursor');
      if (!active()) return;
      if (cursorData == null) {
        final bootstrap = await _json('GET', '/v1/bootstrap');
        if (!active()) return;
        await db.receivePage(
          (bootstrap['records'] as List).cast<Map<String, dynamic>>(),
        );
        if (!active()) return;
        cursorData = {'cursor': bootstrap['cursor']};
        await db.setSetting('sync_cursor', cursorData);
      }
      Future<void> pushChanges() async {
        conflicts = [];
        while (active()) {
          final pending = await db.pending(
            audio: audioAllowed && audioEnabled,
            journal: journalEnabled && journalSupported,
            offset: conflicts.length,
          );
          if (pending.isEmpty) break;
          if (!active()) return;
          final records = <Map<String, Object?>>[];
          var bytes = 128; // JSON envelope, restore marker and separators.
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
            data: {
              'records': records,
              if (_restoreGeneration.isNotEmpty)
                'restoreGeneration': _restoreGeneration,
            },
          );
          if (!active()) return;
          if ((result['accepted'] as List).isNotEmpty) invalidateHistoryCache();
          for (final ack in result['accepted'] as List) {
            final sent = pending.firstWhere(
              (row) => row['kind'] == ack['kind'] && row['id'] == ack['id'],
            );
            await db.acknowledge(sent, ack['revision'] as int);
          }
          if (!active()) return;
          for (final remote
              in (result['conflicts'] as List).cast<Map<String, dynamic>>()) {
            final local = pending.firstWhere(
              (row) =>
                  row['kind'] == remote['kind'] && row['id'] == remote['id'],
            );
            conflicts.add((local: local, remote: remote));
          }
          if (conflicts.isNotEmpty) {
            error = appStrings.syncConflictHint;
          }
          if ((result['accepted'] as List).isEmpty &&
              (result['conflicts'] as List).isEmpty) {
            throw SyncFailure(appStrings.serverRejectedChanges);
          }
        }
      }

      await pushChanges();
      var pendingDeletion = false;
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
          final ready = await db.receivePage(
            (page['records'] as List).cast<Map<String, dynamic>>(),
          );
          pendingDeletion |= ready;
          if (!active()) return;
          cursor = page['cursor'] as int;
          await db.setSetting(cursorKey, {'cursor': cursor});
          if (page['more'] != true) break;
        }
      }

      await pullChanges('sync_cursor', cursorData['cursor'] as int);
      // The first acknowledgement may have been lost. Only a matching note
      // on this account can make an unknown local deletion sendable.
      if (active() && pendingDeletion) await pushChanges();
      if (active() && journalEnabled && journalSupported) {
        final saved = await db.setting('journal_cursor');
        if (!active()) return;
        await pullChanges(
          'journal_cursor',
          saved?['cursor'] as int? ?? 0,
          journal: true,
        );
      }
      if (audioAllowed && audioEnabled && active()) {
        await _uploadRecordings(db, active);
        if (!active()) return;
        if (audioStates.values.any(
          (row) => row.state == AudioSyncState.unavailable,
        )) {
          error ??= appStrings.syncAudioIncomplete;
          return;
        }
        if (audioStates.values.any(
          (row) => row.state == AudioSyncState.deleting,
        )) {
          return;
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
      if (active() || (generation == _generation && sessionExpired)) {
        error = e is SyncFailure ? e.message : appStrings.syncOfflineRetry;
      }
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> _uploadRecordings(
    LocalDatabase db,
    bool Function() active,
  ) async {
    bool allowed() => active() && audioEnabled && audioAllowed;
    final uploaded = await db.setting('uploaded_audio') ?? {};
    final notes = await (await db.database).query(
      'records',
      columns: ['id', 'at'],
      where: "kind='note' AND deleted=0 AND revision>0 AND dirty=0",
      orderBy: 'at DESC,id DESC',
    );
    if (!allowed()) return;
    audioStates.clear();
    for (final row in notes) {
      if (!allowed()) return;
      final id = row['id'] as String;
      final at = DateTime.fromMillisecondsSinceEpoch(row['at'] as int);
      if (_serverAudio?.contains(id) ?? (uploaded[id] == true)) {
        audioStates[id] = (at: at, state: AudioSyncState.uploaded);
        continue;
      }
      audioStates[id] = (at: at, state: AudioSyncState.pending);
      Uint8List? bytes;
      try {
        bytes = await NativeExtras.call<Uint8List>('readNote', {'file': id});
      } catch (_) {
        // A missing file and a decode error both require explicit feedback.
      }
      if (!allowed()) return;
      if (await db.isDeleted('note', id)) {
        if (!allowed()) return;
        audioStates[id] = (at: at, state: AudioSyncState.deleting);
        continue;
      }
      // Consent, generation and ownership can change while either read awaits.
      if (!allowed()) return;
      if (bytes == null || bytes.isEmpty || bytes.length > 20000000) {
        audioStates[id] = (at: at, state: AudioSyncState.unavailable);
        continue;
      }
      await _request('PUT', '/v1/audio/$id', bytes: bytes);
      if (!allowed()) return;
      if (await db.isDeleted('note', id)) {
        if (!allowed()) return;
        audioStates[id] = (at: at, state: AudioSyncState.deleting);
        continue;
      }
      if (!allowed()) return;
      audioStates[id] = (at: at, state: AudioSyncState.uploaded);
      uploaded[id] = true;
      await db.setSetting('uploaded_audio', uploaded);
    }
  }

  Future<void> resolveConflict(
    SyncConflict conflict, {
    required bool keepLocal,
  }) async {
    if (busy ||
        !enabled ||
        !signedIn ||
        !conflicts.contains(conflict) ||
        (keepLocal && conflict.remote['kind'] == 'event')) {
      throw SyncFailure(appStrings.syncConflictChanged);
    }
    final applied = await LocalDatabase.instance.resolveConflict(
      conflict.remote,
      conflict.local,
      keepLocal: keepLocal,
    );
    if (!applied) throw SyncFailure(appStrings.syncConflictChanged);
    conflicts.remove(conflict);
    error = null;
    invalidateHistoryCache();
    notifyListeners();
    await sync();
  }

  Future<String> historyTimeZone() async {
    try {
      return await NativeExtras.call<String>('timeZone') ?? '';
    } catch (_) {
      return '';
    }
  }

  Future<Map<String, dynamic>> summary(
    DateTime from,
    DateTime until, {
    String? timeZone,
  }) async {
    final zone = timeZone ?? await historyTimeZone();
    return _archive(
      '/v1/summary?start=${from.millisecondsSinceEpoch}&end=${until.millisecondsSinceEpoch}&offset_minutes=${until.timeZoneOffset.inMinutes}${zone.isEmpty ? '' : '&time_zone=${Uri.encodeQueryComponent(zone)}'}',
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
    final generation = _generation;
    bool allowed() =>
        generation == _generation &&
        enabled &&
        signedIn &&
        audioEnabled &&
        audioAllowed &&
        !_ringing &&
        _foreground;
    if (!allowed()) {
      throw SyncFailure(appStrings.turnOnAudioSync);
    }
    final rows = await (await LocalDatabase.instance.database).query(
      'records',
      columns: ['id'],
      where: "kind='note' AND id=? AND deleted=0 AND revision>0",
      whereArgs: [id],
    );
    if (rows.isEmpty || !allowed()) {
      throw SyncFailure(appStrings.turnOnAudioSync);
    }
    final response = await _request('GET', '/v1/audio/$id');
    if (!allowed()) throw SyncFailure(appStrings.syncPaused);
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
