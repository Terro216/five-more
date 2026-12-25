import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/theme.dart';
import '../../l10n/strings.dart';
import '../../models/sleep_entry.dart';
import '../../services/native_extras.dart';
import '../../services/sleep_journal.dart';
import '../../services/sync_service.dart';
import '../../widgets/time_composer.dart';

class BedtimeScreen extends StatefulWidget {
  const BedtimeScreen({super.key, required this.journal});
  final SleepJournal journal;
  @override
  State<BedtimeScreen> createState() => _BedtimeScreenState();
}

class _BedtimeScreenState extends State<BedtimeScreen>
    with WidgetsBindingObserver {
  bool _recording = false, _busy = false;
  int _seconds = 0, _limitSeconds = 300;
  Timer? _timer, _playbackTimer;
  String? _error;
  String? _playing;
  SleepJournal get journal => widget.journal;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.valuesOf(context).enabled) {
      if (_recording) unawaited(_stop());
      if (_playing != null) {
        _playing = null;
        unawaited(_stopPlayback());
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && _recording) unawaited(_stop());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _playbackTimer?.cancel();
    if (_recording) unawaited(_saveOnClose());
    unawaited(_stopPlayback());
    super.dispose();
  }

  Future<void> _stopPlayback() async {
    _playbackTimer?.cancel();
    try {
      await NativeExtras.call<void>('stopAudio');
    } catch (_) {}
  }

  Future<void> _run(Future<void> Function() operation) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await operation();
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = e is PlatformException
              ? e.message
              : appStrings.couldntSaveTryAgain,
        );
      }
    }
    if (mounted) {
      setState(() => _busy = false);
      if (_recording && !TickerMode.valuesOf(context).enabled) {
        unawaited(_stop());
      }
    }
  }

  Future<void> _start() => _run(() async {
    await NativeExtras.call<void>('startRecording');
    if (!mounted || !TickerMode.valuesOf(context).enabled) {
      await _saveOnClose();
      return;
    }
    _playbackTimer?.cancel();
    setState(() {
      _recording = true;
      _seconds = 0;
      _limitSeconds = 300;
      _playing = null;
    });
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) return;
      setState(() => _seconds = timer.tick);
      if (_seconds >= _limitSeconds) unawaited(_stop());
    });
  });
  Future<void> _saveRecording() async {
    final raw = await NativeExtras.call<Map>('stopRecording');
    if (raw != null) {
      await journal.addNote(
        VoiceNote(
          file: raw['file'] as String,
          at: DateTime.now(),
          seconds: (raw['seconds'] as num).round(),
        ),
      );
    }
  }

  Future<void> _saveOnClose() async {
    try {
      await _saveRecording();
    } catch (_) {
      // A completed native recording is recovered from disk on the next load.
    }
  }

  Future<void> _stop() async {
    if (!_recording || _busy) return;
    _timer?.cancel();
    setState(() => _recording = false);
    await _run(_saveRecording);
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: journal,
    builder: (context, _) => ListView(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
      children: [
        Text(
          context.strings.aMessageFromYourMorningSelf,
          style: AppTypography.heading,
        ),
        const SizedBox(height: 12),
        Text(
          context.strings.morningMessageDescription,
          style: TextStyle(color: context.palette.muted, height: 1.5),
        ),
        const SizedBox(height: 24),
        FilledButton.icon(
          key: const ValueKey('record-morning-note'),
          onPressed: _busy || !journal.ready
              ? null
              : _recording
              ? _stop
              : _start,
          icon: Icon(_recording ? Icons.stop_rounded : Icons.mic_rounded),
          label: Text(
            _recording
                ? context.strings.save(voiceDurationLabel(_seconds))
                : context.strings.recordVoiceMessage,
            textAlign: TextAlign.center,
          ),
        ),
        if (_recording)
          TextButton(
            onPressed: _busy
                ? null
                : () => _run(() async {
                    await NativeExtras.call<void>('extendRecording');
                    if (mounted) setState(() => _limitSeconds += 300);
                  }),
            child: Text(
              context.strings.add5MinutesLeft(
                voiceDurationLabel(
                  (_limitSeconds - _seconds).clamp(0, _limitSeconds),
                ),
              ),
            ),
          ),
        const SizedBox(height: 8),
        Text(
          context.strings.recordForUpTo5MinutesAdd,
          style: TextStyle(
            color: context.palette.muted,
            fontSize: 12,
            height: 1.5,
          ),
        ),
        const SizedBox(height: 24),
        DropdownButtonFormField<int>(
          initialValue: journal.fallingAsleepMinutes,
          decoration: InputDecoration(
            labelText: context.strings.timeToFallAsleep,
          ),
          items: {0, 10, 20, 30, 45, 60, journal.fallingAsleepMinutes}
              .map(
                (v) => DropdownMenuItem(
                  value: v,
                  child: Text(context.strings.minutesShort(v)),
                ),
              )
              .toList(),
          onChanged: _busy
              ? null
              : (value) {
                  if (value != null) {
                    _run(() => journal.setFallingAsleepMinutes(value));
                  }
                },
        ),
        const SizedBox(height: 24),
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: Text(context.strings.remindMeAtBedtime),
          subtitle: Text(
            context.strings.theNotificationOpensYourMorningRecordings,
          ),
          value: journal.reminder,
          onChanged: _busy || !journal.ready
              ? null
              : (value) => _run(
                  () => journal.configureReminder(
                    value,
                    journal.bedHour,
                    journal.bedMinute,
                  ),
                ),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.bedtime_outlined, color: context.palette.morning),
          title: Text(
            context.strings.myBedtimeIs(
              clockLabel(
                TimeOfDay(hour: journal.bedHour, minute: journal.bedMinute),
              ),
            ),
          ),
          trailing: const Icon(Icons.edit_outlined),
          onTap: _busy
              ? null
              : () async {
                  final picked = await editClock(
                    context,
                    TimeOfDay(hour: journal.bedHour, minute: journal.bedMinute),
                    title: context.strings.bedtime,
                  );
                  if (picked != null && mounted) {
                    await _run(
                      () => journal.configureReminder(
                        journal.reminder,
                        picked.hour,
                        picked.minute,
                      ),
                    );
                  }
                },
        ),
        if (_error != null || journal.error != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              _error ?? journal.error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        const SizedBox(height: 24),
        Text(
          context.strings.morningRecordings(journal.notes.length),
          style: Theme.of(context).textTheme.titleLarge,
        ),
        if (journal.notes.isEmpty)
          Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Text(
              context.strings.yourFirstMessageWillAppearHereAfter,
              style: TextStyle(color: context.palette.muted),
            ),
          ),
        ...journal.notes.reversed.map(
          (note) => ListTile(
            contentPadding: EdgeInsets.zero,
            leading: IconButton(
              tooltip: _playing == note.file
                  ? context.strings.stopPlayback
                  : context.strings.playRecording,
              icon: Icon(
                _playing == note.file
                    ? Icons.stop_rounded
                    : Icons.play_arrow_rounded,
              ),
              onPressed: _busy || _recording
                  ? null
                  : () => _run(() async {
                      if (_playing == note.file) {
                        await _stopPlayback();
                        _playing = null;
                      } else {
                        try {
                          await NativeExtras.call<void>('playNote', {
                            'file': note.file,
                          });
                        } catch (_) {
                          await SyncService.instance.downloadNote(note.file);
                          await NativeExtras.call<void>('playNote', {
                            'file': note.file,
                          });
                        }
                        _playing = note.file;
                        _playbackTimer?.cancel();
                        _playbackTimer = Timer(
                          Duration(seconds: note.seconds + 1),
                          () {
                            if (mounted) setState(() => _playing = null);
                          },
                        );
                      }
                    }),
            ),
            title: Text(
              '${appShortDate(note.at)} · ${clockLabel(TimeOfDay.fromDateTime(note.at))}',
            ),
            subtitle: Text(voiceDurationLabel(note.seconds)),
            trailing: IconButton(
              tooltip: context.strings.deleteRecording,
              icon: const Icon(Icons.delete_outline_rounded),
              onPressed: _busy
                  ? null
                  : () async {
                      final remove = await showDialog<bool>(
                        context: context,
                        builder: (context) => AlertDialog(
                          title: Text(context.strings.deleteThisRecording),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(context, false),
                              child: Text(context.strings.keep),
                            ),
                            TextButton(
                              onPressed: () => Navigator.pop(context, true),
                              child: Text(context.strings.delete),
                            ),
                          ],
                        ),
                      );
                      if (remove == true && mounted) {
                        await _run(() => journal.removeNote(note));
                      }
                    },
            ),
          ),
        ),
      ],
    ),
  );
}
