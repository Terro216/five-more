import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/theme.dart';
import '../../l10n/strings.dart';
import '../../models/sleep_goals.dart';
import '../../services/sleep_journal.dart';
import '../../widgets/duration_editor.dart';
import '../../widgets/time_composer.dart';

class SleepGoalsEditor extends StatefulWidget {
  const SleepGoalsEditor({super.key, required this.journal});
  final SleepJournal journal;
  @override
  State<SleepGoalsEditor> createState() => _SleepGoalsEditorState();
}

class _SleepGoalsEditorState extends State<SleepGoalsEditor> {
  late final _initial = widget.journal.goals;
  late int _duration = _initial.durationMinutes ?? 480;
  late int _bed =
      _initial.bedMinute ??
      widget.journal.bedHour * 60 + widget.journal.bedMinute;
  late int _wake = _initial.wakeMinute ?? 420;
  late int _tolerance = _initial.toleranceMinutes ?? 30;
  late bool _useDuration = _initial.durationMinutes != null;
  late bool _useBed = _initial.bedMinute != null;
  late bool _useWake = _initial.wakeMinute != null;
  bool _saving = false;
  String? _error;

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      await widget.journal.setGoals(
        SleepGoals(
          durationMinutes: _useDuration ? _duration : null,
          bedMinute: _useBed ? _bed : null,
          wakeMinute: _useWake ? _wake : null,
          toleranceMinutes: _useBed || _useWake ? _tolerance : null,
        ),
      );
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = e is PlatformException
            ? e.message ?? context.strings.bedtimeNotScheduled
            : context.strings.couldntSaveTheGoalTryAgain;
      });
    }
  }

  Widget _goal({
    required String id,
    required String title,
    required int value,
    required ValueChanged<int> update,
    bool enabled = true,
    ValueChanged<bool>? toggle,
    int? durationMax,
  }) {
    Future<void> change() async {
      final int? picked;
      if (durationMax == null) {
        final time = await editClock(
          context,
          TimeOfDay(hour: value ~/ 60, minute: value % 60),
          title: title,
        );
        picked = time == null ? null : time.hour * 60 + time.minute;
      } else {
        picked = await editDuration(
          context,
          title: title,
          initial: value,
          max: durationMax,
          min: id == 'duration' ? 1 : 0,
        );
      }
      if (!mounted || picked == null) return;
      final result = picked;
      setState(() {
        toggle?.call(true);
        update(result);
      });
    }

    return ListTile(
      key: ValueKey('goal-$id'),
      contentPadding: EdgeInsets.zero,
      title: Text(title),
      enabled: !_saving,
      onTap: _saving ? null : change,
      subtitle: enabled
          ? Row(
              children: [
                Flexible(
                  child: Text(
                    durationMax == null
                        ? appClockMinute(value)
                        : appDuration(value),
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      color: context.palette.morning,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Icon(
                  Icons.edit_outlined,
                  size: 18,
                  color: context.palette.muted,
                ),
              ],
            )
          : null,
      trailing: toggle == null
          ? null
          : Switch.adaptive(
              key: ValueKey('enable-$id'),
              value: enabled,
              onChanged: _saving ? null : (v) => setState(() => toggle(v)),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = context.strings;
    return Scaffold(
      appBar: AppBar(title: Text(s.myGoal)),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(22, 12, 22, 32),
              children: [
                Text(
                  s.personalGoalPrivacy,
                  style: TextStyle(color: context.palette.muted),
                ),
                const SizedBox(height: 12),
                _goal(
                  id: 'duration',
                  title: s.sleepDuration,
                  value: _duration,
                  enabled: _useDuration,
                  durationMax: 1440,
                  update: (v) => _duration = v,
                  toggle: (v) => _useDuration = v,
                ),
                const Divider(height: 32),
                Text(
                  s.regularSchedule,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                _goal(
                  id: 'bed',
                  title: s.goToBedAt,
                  value: _bed,
                  enabled: _useBed,
                  toggle: (v) => _useBed = v,
                  update: (v) => _bed = v,
                ),
                if (_useBed && widget.journal.reminder)
                  Text(
                    s.bedtimeReminderAt(appClockMinute(_bed)),
                    style: TextStyle(color: context.palette.muted),
                  ),
                _goal(
                  id: 'wake',
                  title: s.wakeUpAt,
                  value: _wake,
                  enabled: _useWake,
                  toggle: (v) => _useWake = v,
                  update: (v) => _wake = v,
                ),
                if (_useBed || _useWake)
                  _goal(
                    id: 'tolerance',
                    title: s.allowedVariation,
                    value: _tolerance,
                    durationMax: 720,
                    update: (v) => _tolerance = v,
                  ),
                if (_error != null)
                  Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                const SizedBox(height: 24),
                FilledButton(
                  onPressed: _saving ? null : _save,
                  child: Text(s.saveGoal),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
