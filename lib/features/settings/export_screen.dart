import 'package:flutter/material.dart';

import '../../app/alarm_controller.dart';
import '../../app/theme.dart';
import '../../l10n/strings.dart';
import '../../services/appearance_settings.dart';
import '../../services/data_export.dart';
import '../../services/local_database.dart';
import '../../services/sleep_journal.dart';
import '../../services/sync_service.dart';

class ExportScreen extends StatefulWidget {
  const ExportScreen({
    super.key,
    required this.controller,
    required this.journal,
  });
  final AlarmController controller;
  final SleepJournal journal;
  @override
  State<ExportScreen> createState() => _ExportScreenState();
}

class _ExportScreenState extends State<ExportScreen> {
  bool _settings = false,
      _journal = false,
      _audio = false,
      _cloud = false,
      _busy = false;
  bool _interrupted = false;
  String? _result;

  Future<void> _save() async {
    if (_busy) return;
    final controller = widget.controller;
    final journal = widget.journal;
    final sync = SyncService.instance;
    final s = context.strings;
    _interrupted = controller.ringing != null;
    void monitor() {
      if (controller.ringing != null) _interrupted = true;
    }

    setState(() {
      _busy = true;
      _result = null;
    });
    controller.addListener(monitor);
    String? message;
    try {
      final missing =
          await DataExport(
            LocalDatabase.instance,
            sync,
            canContinue: () => mounted && !_interrupted,
          ).save(
            journal: _journal,
            audio: _audio,
            cloud: _cloud && sync.enabled && sync.signedIn,
            preferences: _settings
                ? {
                    'alarms': controller.alarms
                        .where((a) => !a.id.startsWith('preview:'))
                        .map(DataExport.alarmFields)
                        .toList(),
                    'theme': AppearanceSettings.instance.mode.name,
                    'language':
                        AppLanguage.instance.value?.languageCode ?? 'system',
                    'sleepGoals': journal.goals.toJson(),
                    'bedHour': journal.bedHour,
                    'bedMinute': journal.bedMinute,
                    'reminder': journal.reminder,
                    'fallingAsleepMinutes': journal.fallingAsleepMinutes,
                  }
                : null,
          );
      if (missing != null) {
        message = missing == 0
            ? s.archiveDone
            : '${s.archiveDone}. ${s.archiveNoAudio}';
      }
    } catch (error) {
      message = _interrupted || error is ExportInterrupted
          ? s.archiveStopped
          : s.archiveFailed;
    } finally {
      controller.removeListener(monitor);
      if (mounted) {
        setState(() {
          _result = message;
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = context.strings, sync = SyncService.instance;
    Widget option(
      String title,
      bool selected,
      ValueChanged<bool> select, {
      String? subtitle,
    }) => SwitchListTile.adaptive(
      contentPadding: EdgeInsets.zero,
      title: Text(title),
      subtitle: subtitle == null ? null : Text(subtitle),
      value: selected,
      onChanged: _busy
          ? null
          : (v) => setState(() {
              _result = null;
              select(v);
            }),
    );
    return Scaffold(
      appBar: AppBar(title: Text(s.exportData)),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(22, 16, 22, 32),
              children: [
                Text(
                  s.historyAndSleepRatings,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 8),
                Text(s.archiveInfo),
                const SizedBox(height: 16),
                if (sync.enabled && sync.signedIn)
                  option(
                    s.archiveCloud,
                    _cloud,
                    (v) => _cloud = v,
                    subtitle: s.archiveCloudHint,
                  ),
                option(s.archiveDiary, _journal, (v) => _journal = v),
                option(
                  s.archiveAudio,
                  _audio,
                  (v) => _audio = v,
                  subtitle: s.archiveAudioHint,
                ),
                option(
                  s.archiveSettings,
                  _settings,
                  (v) => _settings = v,
                  subtitle: s.archiveSettingsHint,
                ),
                const Divider(height: 32),
                Text(
                  s.appDataWarning,
                  style: TextStyle(
                    color: context.palette.morning,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  s.archiveOutput,
                  style: TextStyle(color: context.palette.muted),
                ),
                const SizedBox(height: 20),
                FilledButton.icon(
                  key: const ValueKey('save-archive'),
                  onPressed: _busy ? null : _save,
                  icon: const Icon(Icons.file_download_outlined),
                  label: Text(
                    _busy ? s.archiveBusy : s.archiveSave,
                    textAlign: TextAlign.center,
                  ),
                ),
                if (_result != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Semantics(
                      liveRegion: true,
                      child: Text(_result!, textAlign: TextAlign.center),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
