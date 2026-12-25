import 'package:flutter/material.dart';

import '../../app/alarm_controller.dart';
import '../../app/theme.dart';
import '../../l10n/strings.dart';
import '../../services/appearance_settings.dart';
import '../../services/native_extras.dart';
import '../../services/sleep_journal.dart';
import '../../services/sync_service.dart';
import '../alarms/device_check_screen.dart';
import '../challenges/phrase_settings.dart';
import '../sleep/sleep_goals_editor.dart';
import '../sync/sync_screen.dart';
import 'export_screen.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({
    super.key,
    required this.controller,
    required this.journal,
  });
  final AlarmController controller;
  final SleepJournal journal;

  @override
  Widget build(BuildContext context) {
    final s = context.strings;
    final appearance = AppearanceSettings.instance;
    Widget group(String title) => Padding(
      padding: const EdgeInsets.only(top: 22, bottom: 8),
      child: Text(
        title,
        style: TextStyle(
          color: context.palette.morning,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
    Widget link(IconData icon, String title, VoidCallback? open, {Key? key}) =>
        ListTile(
          key: key,
          contentPadding: EdgeInsets.zero,
          leading: Icon(icon),
          title: Text(title),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: open,
        );
    Future<void> push(Widget screen) => Navigator.push<void>(
      context,
      MaterialPageRoute(builder: (_) => screen),
    );
    return Scaffold(
      appBar: AppBar(title: Text(s.settingsTitle)),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: ListenableBuilder(
              listenable: Listenable.merge([appearance, journal, controller]),
              builder: (context, _) => ListView(
                padding: const EdgeInsets.fromLTRB(22, 0, 22, 32),
                children: [
                  group(s.appearanceGroup),
                  DropdownButtonFormField<ThemeMode>(
                    key: const ValueKey('toggle-theme'),
                    initialValue: appearance.mode,
                    isExpanded: true,
                    decoration: InputDecoration(labelText: s.themeSetting),
                    items: [
                      for (final (mode, title) in [
                        (ThemeMode.system, s.systemThemeOption),
                        (ThemeMode.light, s.lightTheme),
                        (ThemeMode.dark, s.darkTheme),
                      ])
                        DropdownMenuItem(value: mode, child: Text(title)),
                    ],
                    onChanged: appearance.saving
                        ? null
                        : (value) async {
                            if (value == null) return;
                            try {
                              await appearance.select(value);
                            } catch (_) {
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text(s.themeSaveError)),
                                );
                              }
                            }
                          },
                  ),
                  const SizedBox(height: 16),
                  _LanguageSetting(),
                  group(s.alarmGroup),
                  link(
                    Icons.phonelink_ring_outlined,
                    s.phoneCheck,
                    () => push(DeviceCheckScreen(controller: controller)),
                  ),
                  link(
                    Icons.bedtime_outlined,
                    s.remindMeAtBedtime,
                    () => Navigator.pop(context, true),
                  ),
                  link(
                    Icons.flag_outlined,
                    s.myGoal,
                    journal.ready
                        ? () => push(SleepGoalsEditor(journal: journal))
                        : null,
                  ),
                  const PhraseSettings(),
                  group(s.dataGroup),
                  link(Icons.cloud_outlined, s.syncLabel, () async {
                    await push(SyncScreen(sync: SyncService.instance));
                    if (context.mounted) await journal.load();
                  }),
                  if (controller.device.platform == 'android')
                    link(
                      Icons.file_download_outlined,
                      s.exportData,
                      () => push(
                        ExportScreen(controller: controller, journal: journal),
                      ),
                      key: const ValueKey('export-data'),
                    ),
                  const Divider(height: 28),
                  link(
                    Icons.info_outline_rounded,
                    s.about,
                    () => _about(context),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _about(BuildContext context) async {
    final version = NativeExtras.version();
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.strings.appName),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            FutureBuilder<String>(
              future: version,
              builder: (context, snapshot) =>
                  Text(context.strings.aboutDescription(snapshot.data ?? '…')),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(context.strings.gotIt),
          ),
        ],
      ),
    );
  }
}

class _LanguageSetting extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final language = AppLanguage.instance;
    Future<void> change(Future<void> Function() action) async {
      try {
        await action();
      } catch (_) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.strings.languageSaveError)),
          );
        }
      }
    }

    if (language.usesIosSettings) {
      return TextButton.icon(
        icon: const Icon(Icons.language),
        label: Text(context.strings.appLanguage),
        onPressed: () => change(language.openIosSettings),
      );
    }
    return ValueListenableBuilder(
      valueListenable: language,
      builder: (context, selected, _) => DropdownButtonFormField<String>(
        key: ValueKey(selected),
        initialValue: selected?.languageCode ?? '',
        decoration: InputDecoration(labelText: context.strings.appLanguage),
        isExpanded: true,
        items: [
          DropdownMenuItem(
            value: '',
            child: Text(context.strings.systemLanguage),
          ),
          const DropdownMenuItem(value: 'en', child: Text('English')),
          const DropdownMenuItem(value: 'ru', child: Text('Русский')),
        ],
        onChanged: (code) => change(
          () => language.select(
            code == null || code.isEmpty ? null : Locale(code),
          ),
        ),
      ),
    );
  }
}
