import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/theme.dart';
import '../../l10n/strings.dart';
import '../../models/alarm.dart';
import '../../models/sleep_entry.dart';
import '../../services/sync_service.dart';

class SyncScreen extends StatefulWidget {
  const SyncScreen({super.key, required this.sync});
  final SyncService sync;
  @override
  State<SyncScreen> createState() => _SyncScreenState();
}

class _SyncScreenState extends State<SyncScreen> {
  late final _endpoint = TextEditingController(text: widget.sync.endpoint);
  final _recovery = TextEditingController();
  bool _working = false;
  String? _error;
  SyncService get sync => widget.sync;

  @override
  void initState() {
    super.initState();
    if (sync.signedIn && sync.ready) _run(sync.refreshAccount);
  }

  @override
  void dispose() {
    _endpoint.dispose();
    _recovery.dispose();
    super.dispose();
  }

  Future<void> _run(
    Future<void> Function() operation, {
    String? failureMessage,
    bool withdrawingConsent = false,
  }) async {
    // A transfer can be waiting on the native file reader. Revocation must
    // reach the service immediately, including when a login started sync.
    final ownsProgress = !_working;
    if (!ownsProgress && !withdrawingConsent) return;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await operation();
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = e is SyncFailure
              ? e.message
              : failureMessage ?? appStrings.couldntCompleteTheActionTryAgain,
        );
      }
    } finally {
      if (mounted && ownsProgress) setState(() => _working = false);
    }
  }

  ValueChanged<bool>? _consentToggle(
    bool enabled,
    Future<void> Function(bool) change,
  ) {
    if (_working && !enabled) return null;
    return (value) => _run(() => change(value), withdrawingConsent: !value);
  }

  Future<void> _showRecovery(String? key) async {
    if (key == null || !mounted) return;
    final saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: false,
        child: AlertDialog(
          scrollable: true,
          title: Text(context.strings.saveYourRecoveryKey),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(context.strings.recoveryKeyExplanation),
              const SizedBox(height: 16),
              SelectableText(key),
              TextButton.icon(
                onPressed: () => Clipboard.setData(ClipboardData(text: key)),
                icon: const Icon(Icons.copy_rounded),
                label: Text(context.strings.copyKey),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.strings.iveSavedMyKey),
            ),
          ],
        ),
      ),
    );
    if (saved == true) await sync.acknowledgeRecoveryKey();
  }

  Future<void> _detach() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.strings.syncDetach),
        content: Text(context.strings.syncDetachDetails),
        scrollable: true,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.strings.syncKeepOffline),
          ),
        ],
      ),
    );
    if (mounted && confirmed == true) await _run(sync.detachHistory);
  }

  String _describe(Map<String, Object?> row) {
    final strings = context.strings;
    final raw = row['data'];
    final data =
        (raw is String ? jsonDecode(raw) : raw) as Map<String, dynamic>;
    String time(Object? millis) => millis is int && millis > 0
        ? appDateTime(DateTime.fromMillisecondsSinceEpoch(millis))
        : '';
    final date = time(row['at']);
    if (row['deleted'] == 1 || row['deleted'] == true) {
      return [date, strings.syncDeleted].where((s) => s.isNotEmpty).join(' · ');
    }
    return switch (row['kind']) {
      'sleep' => [
        '${time(data['bedAt'])} – ${time(data['wokeAt'])}',
        strings.sleepRatingsSummary(
          data['sleepQuality'] as int,
          data['wakeQuality'] as int,
          '',
        ),
      ].join('\n'),
      'journal' => [
        if (date.isNotEmpty) date,
        if (data['skipped'] == true) strings.ratingSkipped,
        data['comment'] as String? ?? strings.syncNoComment,
        if (data['estimate'] is Map &&
            data['estimate']['bedtimeCandidate'] is int)
          time(data['estimate']['bedtimeCandidate']),
      ].join('\n'),
      'note' => '$date · ${voiceDurationLabel(data['seconds'] as int)}',
      _ => '$date · ${AlarmEvent.fromJson(data).label}',
    };
  }

  Widget _conflict(SyncConflict conflict) {
    final strings = context.strings;
    Widget choice(String label, String preview, bool keep) => Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: Theme.of(context).textTheme.titleSmall),
          SelectableText(preview),
          if (!keep || conflict.remote['kind'] != 'event')
            OutlinedButton(
              onPressed: _working || sync.busy
                  ? null
                  : () => _run(
                      () => sync.resolveConflict(conflict, keepLocal: keep),
                    ),
              child: Text(
                keep ? strings.syncKeepPhone : strings.syncKeepServer,
              ),
            ),
        ],
      ),
    );
    return ExpansionTile(
      key: ValueKey(
        "conflict-${conflict.remote['kind']}-${conflict.remote['id']}",
      ),
      tilePadding: EdgeInsets.zero,
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      title: Text(switch (conflict.remote['kind']) {
        'journal' => strings.sleepDiary,
        'sleep' => strings.sleepQuality,
        'note' => strings.uploadVoiceRecordings,
        _ => strings.alarmEvent,
      }),
      subtitle: Text(
        _describe(conflict.local).split('\n').first,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      children: [
        choice(strings.thisPhonesVersion, _describe(conflict.local), true),
        choice(strings.serverVersion, _describe(conflict.remote), false),
      ],
    );
  }

  void _showAudioStates() {
    Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (context) => Scaffold(
          appBar: AppBar(title: Text(context.strings.syncAudioStatus)),
          body: AnimatedBuilder(
            animation: sync,
            builder: (context, _) {
              final current = sync.audioStates.values.toList();
              return ListView.builder(
                itemCount: current.length,
                itemBuilder: (context, index) {
                  final item = current[index];
                  return ListTile(
                    title: Text(appDateTime(item.at)),
                    subtitle: Text(switch (item.state) {
                      AudioSyncState.uploaded =>
                        context.strings.syncAudioUploaded,
                      AudioSyncState.pending =>
                        context.strings.syncAudioPending,
                      AudioSyncState.deleting =>
                        context.strings.syncAudioDeleting,
                      AudioSyncState.unavailable =>
                        context.strings.syncAudioUnavailable,
                    }),
                  );
                },
              );
            },
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: sync,
    builder: (context, _) => Scaffold(
      appBar: AppBar(title: Text(context.strings.syncLabel)),
      body: ListView(
        padding:
            MediaQuery.paddingOf(context).copyWith(top: 0) +
            const EdgeInsets.all(20),
        children: [
          if (kIsWeb)
            Text(context.strings.syncIsAvailableInTheMobileApp)
          else if (sync.loadFailed)
            OutlinedButton(
              onPressed: _working
                  ? null
                  : () => _run(() async {
                      await sync.load();
                      if (mounted) _endpoint.text = sync.endpoint;
                    }),
              child: Text(context.strings.tryAgain),
            )
          else if (!sync.ready)
            const LinearProgressIndicator()
          else if (sync.recoveryInProgress) ...[
            Text(context.strings.syncRecoveryPending),
            const SizedBox(height: 12),
            if (sync.pendingRecoveryKey != null)
              FilledButton(
                onPressed: _working
                    ? null
                    : () => _run(() => _showRecovery(sync.pendingRecoveryKey)),
                child: Text(context.strings.saveRecoveryKey),
              )
            else
              FilledButton(
                onPressed: _working
                    ? null
                    : () => _run(() async {
                        final key = await sync.resumeRecovery();
                        _recovery.clear();
                        await _showRecovery(key);
                        await sync.sync();
                      }),
                child: Text(context.strings.syncResumeRecovery),
              ),
          ] else if (!sync.signedIn) ...[
            Text(
              context.strings.takeYourHistoryWithYou,
              style: AppTypography.heading,
            ),
            const SizedBox(height: 12),
            Text(
              context.strings.historySyncPrivacy,
              style: TextStyle(color: context.palette.muted, height: 1.5),
            ),
            const SizedBox(height: 20),
            if (SyncService.defaultEndpoint.isEmpty) ...[
              TextField(
                controller: _endpoint,
                enabled: !_working,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  labelText: context.strings.serverAddress,
                  hintText: 'https://…',
                ),
              ),
              const SizedBox(height: 16),
            ],
            if (!sync.historyBound)
              FilledButton(
                onPressed: _working
                    ? null
                    : () => _run(
                        () async {
                          sync.configureEndpoint(_endpoint.text);
                          await _showRecovery(await sync.register());
                          await sync.sync();
                        },
                        failureMessage:
                            context.strings.passkeyRegistrationError,
                      ),
                child: Text(context.strings.enableWithPasskey),
              ),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: _working
                  ? null
                  : () => _run(() async {
                      sync.configureEndpoint(_endpoint.text);
                      await sync.login();
                      await sync.sync();
                    }, failureMessage: context.strings.passkeySignInError),
              child: Text(context.strings.signInWithPasskey),
            ),
            const SizedBox(height: 16),
            ExpansionTile(
              title: Text(context.strings.recoverAccess),
              tilePadding: EdgeInsets.zero,
              children: [
                TextField(
                  controller: _recovery,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: context.strings.recoveryKey,
                  ),
                ),
                const SizedBox(height: 12),
                TextButton(
                  onPressed: _working
                      ? null
                      : () => _run(
                          () async {
                            sync.configureEndpoint(_endpoint.text);
                            final key = await sync.recover(_recovery.text);
                            _recovery.clear();
                            await _showRecovery(key);
                            await sync.sync();
                          },
                          failureMessage: context.strings.accountRecoveryError,
                        ),
                  child: Text(context.strings.recover),
                ),
              ],
            ),
            if (sync.historyBound)
              TextButton(
                onPressed: _working || sync.busy ? null : _detach,
                child: Text(context.strings.syncDetach),
              ),
          ] else ...[
            if (sync.pendingRecoveryKey != null) ...[
              Text(context.strings.syncSaveBeforeLogout),
              FilledButton(
                onPressed: _working
                    ? null
                    : () => _run(() => _showRecovery(sync.pendingRecoveryKey)),
                child: Text(context.strings.saveRecoveryKey),
              ),
            ],
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: Text(context.strings.historyAndSleepRatings),
              subtitle: Text(context.strings.sendChangesWhileTheAppIsOpen),
              value: sync.enabled,
              onChanged: _consentToggle(sync.enabled, sync.setEnabled),
            ),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: Text(context.strings.sleepDiary),
              subtitle: Text(context.strings.journalSyncScope),
              value: sync.journalEnabled,
              onChanged: sync.enabled || sync.journalEnabled
                  ? _consentToggle(sync.journalEnabled, sync.setJournalEnabled)
                  : null,
            ),
            if (sync.audioAllowed)
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: Text(context.strings.uploadVoiceRecordings),
                subtitle: Text(
                  context.strings.theServerCanReadTheseRecordingsAvailable,
                ),
                value: sync.audioEnabled,
                onChanged: sync.enabled || sync.audioEnabled
                    ? _consentToggle(sync.audioEnabled, sync.setAudioEnabled)
                    : null,
              ),
            if (sync.audioEnabled &&
                sync.enabled &&
                sync.audioStates.isNotEmpty)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(context.strings.syncAudioStatus),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: _showAudioStates,
              ),
            const SizedBox(height: 12),
            Text(
              sync.busy
                  ? context.strings.syncing
                  : sync.lastSynced == null
                  ? context.strings.notSyncedYet
                  : context.strings.lastSynced(
                      appDateTime(sync.lastSynced!.toLocal()),
                    ),
              style: TextStyle(color: context.palette.muted),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed:
                  _working || sync.busy || !sync.enabled || sync.sessionExpired
                  ? null
                  : () => _run(sync.sync),
              icon: const Icon(Icons.sync_rounded),
              label: Text(context.strings.syncNow),
            ),
            if (sync.conflicts.isNotEmpty) ...[
              const SizedBox(height: 16),
              Text(context.strings.ratingConflictPrompt),
              for (final conflict in sync.conflicts) _conflict(conflict),
            ],
            const SizedBox(height: 24),
            Text(
              context.strings.accountAccess,
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
            ),
            TextButton.icon(
              onPressed: _working
                  ? null
                  : () => _run(
                      () async {
                        await sync.register(addPasskey: true);
                      },
                      failureMessage:
                          context.strings.couldntAddAPasskeyTryAgain,
                    ),
              icon: const Icon(Icons.key_rounded),
              label: Text(context.strings.addPasskey),
            ),
            ...sync.sessions.map(
              (session) => ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(session['name'] as String),
                subtitle: Text(
                  session['id'] == sync.sessionId
                      ? context.strings.thisSession
                      : context.strings.anotherDeviceOrSession,
                ),
                trailing: session['id'] == sync.sessionId
                    ? null
                    : IconButton(
                        tooltip: context.strings.revokeAccess,
                        icon: const Icon(Icons.logout_rounded),
                        onPressed: _working
                            ? null
                            : () => _run(
                                () =>
                                    sync.revokeSession(session['id'] as String),
                              ),
                      ),
              ),
            ),
            const SizedBox(height: 16),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text(context.strings.accountId),
              children: [
                SelectableText(sync.accountId ?? ''),
                TextButton.icon(
                  onPressed: () async {
                    await Clipboard.setData(
                      ClipboardData(text: sync.accountId ?? ''),
                    );
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(context.strings.accountIdCopied),
                        ),
                      );
                    }
                  },
                  icon: const Icon(Icons.copy_outlined),
                  label: Text(context.strings.copy),
                ),
              ],
            ),
            const SizedBox(height: 32),
            const Divider(),
            const SizedBox(height: 16),
            TextButton(
              onPressed: _working || sync.pendingRecoveryKey != null
                  ? null
                  : () async {
                      final confirmed = await showDialog<bool>(
                        context: context,
                        builder: (context) => AlertDialog(
                          scrollable: true,
                          title: Text(context.strings.signOutOnThisPhone),
                          content: Text(context.strings.signOutConfirmation),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(context, false),
                              child: Text(context.strings.cancel),
                            ),
                            FilledButton(
                              onPressed: () => Navigator.pop(context, true),
                              child: Text(context.strings.signOut),
                            ),
                          ],
                        ),
                      );
                      if (confirmed == true && mounted) {
                        await _run(sync.signOut);
                      }
                    },
              child: Text(context.strings.signOutOnThisPhoneLabel),
            ),
            TextButton(
              onPressed: _working
                  ? null
                  : () async {
                      final remove = await showDialog<bool>(
                        context: context,
                        builder: (context) => AlertDialog(
                          title: Text(context.strings.deleteAccount),
                          content: Text(
                            context.strings.deleteAccountConfirmation,
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(context, false),
                              child: Text(context.strings.cancel),
                            ),
                            TextButton(
                              onPressed: () => Navigator.pop(context, true),
                              child: Text(context.strings.delete),
                            ),
                          ],
                        ),
                      );
                      if (remove == true && mounted) {
                        await _run(sync.deleteAccount);
                      }
                    },
              child: Text(context.strings.deleteAccountAndServerHistory),
            ),
          ],
          if (_error != null || sync.error != null)
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: Semantics(
                liveRegion: true,
                child: Text(
                  _error ?? sync.error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            ),
          if (_working)
            const Padding(
              padding: EdgeInsets.only(top: 16),
              child: LinearProgressIndicator(),
            ),
        ],
      ),
    ),
  );
}
