import 'package:flutter/material.dart';

import '../../app/alarm_controller.dart';
import '../../app/theme.dart';
import '../../l10n/strings.dart';
import '../../models/alarm.dart';
import '../../models/sleep_entry.dart';
import '../../models/sleep_session.dart';
import '../../services/local_database.dart';
import '../../services/sleep_journal.dart';
import '../../widgets/time_composer.dart';

String sleepDateLabel(DateTime at) => appDate(at);

Future<void> openSleepWithoutAlarm(
  BuildContext context,
  SleepJournal journal,
  AlarmController controller, {
  SleepEntry? entry,
}) => Navigator.push(
  context,
  MaterialPageRoute<void>(
    builder: (_) => SleepReview.withoutAlarm(
      journal: journal,
      controller: controller,
      entry: entry,
    ),
  ),
);

class SleepReview extends StatefulWidget {
  const SleepReview({
    super.key,
    required this.journal,
    required AlarmEvent this.event,
    this.session,
    this.controller,
    this.archiveSessions,
  }) : entry = null;
  const SleepReview.withoutAlarm({
    super.key,
    required this.journal,
    required AlarmController this.controller,
    this.entry,
  }) : event = null,
       archiveSessions = null,
       session = null;
  final SleepJournal journal;
  final AlarmEvent? event;
  final SleepEntry? entry;
  final SleepSession? session;
  final List<SleepSession>? archiveSessions;
  final AlarmController? controller;
  @override
  State<SleepReview> createState() => _SleepReviewState();
}

class _SleepReviewState extends State<SleepReview> {
  int? _sleep, _wake;
  late final SleepReviewBase _base;
  final _comment = TextEditingController();
  bool _saving = false, _separate = false;
  bool _bedEdited = false, _wakeEdited = false;
  late SleepSession? _current = widget.session;
  SleepSession? _previous;
  bool _combine = false;
  (TimeOfDay, bool, bool)? _beforeSplit;
  SleepSession? get _session =>
      _combine ? _previous!.followedBy(_current!) : _current;
  bool get _manual => widget.event == null;
  AlarmEvent? get _event => _session?.lastEvent ?? widget.event;
  late final String _initialId =
      widget.entry?.occurrenceId ??
      _session?.id ??
      widget.event?.occurrenceId ??
      'manual:${newAlarmId()}';
  late DateTime _wakeAt = _event?.at ?? widget.controller!.now;
  bool get _needsBed => _manual && !_confirmed && !_bedTouched;
  bool _confirmed = false;
  DateTime? _originalBedAt;
  String? _originalBedSource;
  bool _bedTouched = false;
  DateTime get _estimatedSleep {
    final journal = widget.journal;
    final latency = Duration(minutes: journal.fallingAsleepMinutes);
    final setup = _session?.bedtimeCandidate;
    if (setup != null) return setup.add(latency);
    // Both setup and habit describe going to bed. Add sleep latency once,
    // using the offset at each endpoint when a clock change falls in between.
    final latest = _wakeAt.subtract(latency);
    DateTime bedtime(int day) => DateTime(
      latest.year,
      latest.month,
      day,
      journal.bedHour,
      journal.bedMinute,
    );
    final today = bedtime(latest.day);
    return (today.isBefore(latest) ? today : bedtime(latest.day - 1)).add(
      latency,
    );
  }

  late TimeOfDay _bed = TimeOfDay.fromDateTime(_estimatedSleep);
  String? _error;
  @override
  void initState() {
    super.initState();
    if (!_manual) widget.controller?.addListener(_newEvents);
    final existing = widget.journal.entries
        .where((e) => e.occurrenceId == _initialId)
        .firstOrNull;
    _comment.text = widget.journal.comments[_initialId] as String? ?? '';
    _base = (
      entry: existing?.toJson(),
      comment: _comment.text.isEmpty ? null : _comment.text,
    );
    if (_manual) {
      _wakeAt = DateTime(
        _wakeAt.year,
        _wakeAt.month,
        _wakeAt.day,
        _wakeAt.hour,
        _wakeAt.minute,
      );
    }
    if (existing == null && _current != null && widget.controller != null) {
      final sessions =
          widget.archiveSessions ??
          widget.journal.sessionsFor(widget.controller!.sleepEvents);
      final index = sessions.indexWhere((s) => s.id == _current!.id);
      if (index > 0) {
        final earlier = sessions[index - 1];
        // An ambiguous gap needs a choice. Never absorb an existing review.
        if (_wakeAt.difference(earlier.lastEvent.at) <=
                const Duration(hours: 6) &&
            widget.journal.reviewFor(earlier) == null &&
            !earlier.occurrences.any(widget.journal.skipped.contains)) {
          _previous = earlier;
        }
      }
    }
    if (existing != null) {
      _confirmed = true;
      _originalBedAt = existing.bedAt;
      _originalBedSource = existing.bedSource;
      _sleep = existing.sleepQuality;
      _wake = existing.wakeQuality;
      _bed = TimeOfDay.fromDateTime(existing.bedAt);
      _bedEdited = existing.bedSource == 'manual';
      _wakeAt = existing.wokeAt;
      _wakeEdited = existing.wakeSource == 'manual';
      _separate = existing.separate;
    }
  }

  void _newEvents() {
    if (!mounted || _saving || _confirmed) return;
    final candidates = widget.journal.sessionsFor(
      widget.controller!.sleepEvents,
    );
    final updated = candidates
        .where((s) => s.occurrences.contains(widget.event!.occurrenceId))
        .firstOrNull;
    if (updated == null || updated.lastEvent.eventId == _event!.eventId) return;
    setState(() {
      _current = updated;
      if (_previous != null && updated.occurrences.contains(_previous!.id)) {
        _combine = false;
        _previous = null;
      }
      if (!_wakeEdited) _wakeAt = updated.lastEvent.at;
      if (!_bedEdited) _bed = TimeOfDay.fromDateTime(_estimatedSleep);
    });
  }

  @override
  void dispose() {
    if (!_manual) widget.controller?.removeListener(_newEvents);
    _comment.dispose();
    super.dispose();
  }

  DateTime? get _bedAt {
    if (_separate && !_confirmed) {
      return _current?.splitBedtime(_bed.hour, _bed.minute, _wakeAt);
    }
    if (!_bedTouched && _originalBedAt != null) return _originalBedAt!;
    if (!_bedEdited && !_confirmed) return _estimatedSleep;
    final wake = _wakeAt;
    var value = DateTime(
      wake.year,
      wake.month,
      wake.day,
      _bed.hour,
      _bed.minute,
    );
    if (!value.isBefore(wake)) {
      value = DateTime(
        wake.year,
        wake.month,
        wake.day - 1,
        _bed.hour,
        _bed.minute,
      );
    }
    return value;
  }

  Widget _duration(BuildContext context) {
    final bedAt = _bedAt;
    if (bedAt == null) {
      final start = _current?.previousDismissal;
      final end = _event!.at.isBefore(_wakeAt) ? _event!.at : _wakeAt;
      return Text(
        start == null || !start.isBefore(end)
            ? context.strings.invalidSleepInterval
            : context.strings.sleepSplitRange(
                clockLabel(TimeOfDay.fromDateTime(start)),
                clockLabel(TimeOfDay.fromDateTime(end)),
              ),
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      );
    }
    return Text(
      context.strings.estimatedSleep(remainingLabel(_wakeAt, bedAt)),
      style: TextStyle(color: context.palette.morning),
    );
  }

  void _updateWake(DateTime date, TimeOfDay time) {
    setState(() {
      _wakeAt = DateTime(
        date.year,
        date.month,
        date.day,
        time.hour,
        time.minute,
      );
      _wakeEdited = true;
      if (!_bedEdited && !_confirmed) {
        _bed = TimeOfDay.fromDateTime(_estimatedSleep);
      }
      if (_manual && _confirmed) _bedTouched = true;
      _error = null;
    });
  }

  Future<void> _pickDate() async {
    final now = widget.controller!.now;
    final date = await showDatePicker(
      context: context,
      firstDate: DateTime(1970),
      lastDate: now,
      initialDate: _wakeAt.isAfter(now) ? now : _wakeAt,
      currentDate: now,
      helpText: context.strings.wakeDate,
    );
    if (date != null && mounted) {
      _updateWake(date, TimeOfDay.fromDateTime(_wakeAt));
    }
  }

  Widget _rating(
    String title,
    String endpoints,
    int? value,
    ValueChanged<int> change,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(title, style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 8),
      Wrap(
        spacing: 6,
        runSpacing: 8,
        children: List.generate(
          5,
          (i) => ChoiceChip(
            label: Text('${i + 1}'),
            selected: value == i + 1,
            onSelected: _saving ? null : (_) => change(i + 1),
          ),
        ),
      ),
      Text(
        endpoints,
        style: TextStyle(color: context.palette.muted, fontSize: 12),
      ),
    ],
  );
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(context.strings.howDidYouSleep)),
    body: ListView(
      padding:
          MediaQuery.paddingOf(context).copyWith(top: 0) +
          const EdgeInsets.all(24),
      children: [
        if (_manual)
          ListTile(
            key: const ValueKey('sleep-wake-date'),
            contentPadding: EdgeInsets.zero,
            title: Text(context.strings.sleepWithoutAlarm),
            subtitle: Text(context.strings.wokeOn(sleepDateLabel(_wakeAt))),
            trailing: const Icon(Icons.calendar_today_outlined),
            onTap: _saving ? null : _pickDate,
          )
        else
          Text(
            context.strings.sleepEnding(sleepDateLabel(_wakeAt)),
            style: Theme.of(context).textTheme.titleLarge,
          ),
        const SizedBox(height: 24),
        _rating(
          context.strings.sleepQuality,
          context.strings.label1Poor5Good,
          _sleep,
          (v) => setState(() {
            _error = null;
            _sleep = v;
          }),
        ),
        const SizedBox(height: 24),
        _rating(
          context.strings.easeOfWaking,
          context.strings.label1Difficult5Easy,
          _wake,
          (v) => setState(() {
            _error = null;
            _wake = v;
          }),
        ),
        const SizedBox(height: 24),
        ListTile(
          key: const ValueKey('sleep-bed-time'),
          contentPadding: EdgeInsets.zero,
          title: Text(context.strings.estimatedTimeYouFellAsleep),
          subtitle: _needsBed
              ? Text(context.strings.chooseSleepTime)
              : _manual
              ? Text('${clockLabel(_bed)} · ${sleepDateLabel(_bedAt!)}')
              : Text(
                  '${clockLabel(_bed)} · ${_bedEdited
                      ? context.strings.enteredManually
                      : (_originalBedSource ?? (_session?.bedtimeCandidate == null ? "habit" : "alarm_setup")) == "habit"
                      ? context.strings.usualBedtime
                      : context.strings.alarmSetupMin(widget.journal.fallingAsleepMinutes)}',
                ),
          trailing: const Icon(Icons.edit_outlined),
          onTap: _saving
              ? null
              : () async {
                  final value = await editClock(
                    context,
                    _bed,
                    title: context.strings.whenDidYouFallAsleep,
                  );
                  if (value != null && mounted) {
                    setState(() {
                      _bed = value;
                      _bedEdited = true;
                      _bedTouched = true;
                      _error = null;
                    });
                  }
                },
        ),
        ListTile(
          key: const ValueKey('sleep-wake-time'),
          contentPadding: EdgeInsets.zero,
          title: Text(context.strings.wakeUpTime),
          subtitle: Text(
            _manual || _wakeEdited
                ? clockLabel(TimeOfDay.fromDateTime(_wakeAt))
                : context.strings.fromDismissal(
                    clockLabel(TimeOfDay.fromDateTime(_wakeAt)),
                  ),
          ),
          trailing: const Icon(Icons.edit_outlined),
          onTap: _saving
              ? null
              : () async {
                  final value = await editClock(
                    context,
                    TimeOfDay.fromDateTime(_wakeAt),
                    title: context.strings.whenDidYouWakeUp,
                  );
                  if (value != null && mounted) {
                    _updateWake(_wakeAt, value);
                  }
                },
        ),
        if (_previous != null && !_separate)
          SwitchListTile.adaptive(
            key: const ValueKey('combine-sleep'),
            contentPadding: EdgeInsets.zero,
            title: Text(
              context.strings.joinEarlierSleep(
                clockLabel(TimeOfDay.fromDateTime(_previous!.lastEvent.at)),
              ),
            ),
            value: _combine,
            onChanged: _saving
                ? null
                : (value) => setState(() {
                    _combine = value;
                    if (!_bedEdited) {
                      _bed = TimeOfDay.fromDateTime(_estimatedSleep);
                    }
                  }),
          ),
        if (!_confirmed && !_combine && (_session?.occurrences.length ?? 0) > 1)
          SwitchListTile.adaptive(
            key: const ValueKey('split-sleep'),
            contentPadding: EdgeInsets.zero,
            title: Text(context.strings.iSleptAgainBetweenAlarms),
            value: _separate,
            onChanged: _saving
                ? null
                : (value) async {
                    if (!value) {
                      setState(() {
                        _separate = false;
                        _error = null;
                        final original = _beforeSplit!;
                        _bedEdited = original.$2;
                        _bedTouched = original.$3;
                        _bed = _bedEdited
                            ? original.$1
                            : TimeOfDay.fromDateTime(_estimatedSleep);
                        _beforeSplit = null;
                      });
                      return;
                    }
                    final bed = await editClock(
                      context,
                      TimeOfDay.fromDateTime(
                        _current?.previousDismissal ?? _wakeAt,
                      ),
                      title: context.strings.whenDidYouFallAsleepAgain,
                    );
                    if (!mounted || bed == null) return;
                    setState(() {
                      _beforeSplit = (_bed, _bedEdited, _bedTouched);
                      _error = null;
                      _separate = true;
                      _bed = bed;
                      _bedTouched = true;
                      _bedEdited = true;
                    });
                  },
          ),
        if (!_needsBed) _duration(context),
        const SizedBox(height: 24),
        TextField(
          controller: _comment,
          enabled: !_saving,
          minLines: 2,
          maxLines: 5,
          maxLength: 1000,
          decoration: InputDecoration(
            labelText: context.strings.sleepNote,
            hintText: context.strings.whatWouldYouLikeToRememberAbout,
          ),
        ),
        const SizedBox(height: 8),
        if (_error != null)
          Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        const SizedBox(height: 24),
        FilledButton(
          onPressed: _saving || _bedAt == null
              ? null
              : () async {
                  if (_needsBed) {
                    setState(() => _error = context.strings.chooseSleepTime);
                    return;
                  }
                  if (_manual && _wakeAt.isAfter(widget.controller!.now)) {
                    setState(() => _error = context.strings.futureWakeTime);
                    return;
                  }
                  final bedAt = _bedAt;
                  if (bedAt == null ||
                      !bedAt.isBefore(_wakeAt) ||
                      (_manual && _bed == TimeOfDay.fromDateTime(_wakeAt))) {
                    setState(
                      () => _error = context.strings.invalidSleepInterval,
                    );
                    return;
                  }
                  if (_sleep == null || _wake == null) {
                    setState(() => _error = context.strings.chooseBothRatings);
                    return;
                  }
                  if (_combine &&
                      (widget.journal.reviewFor(_previous!) != null ||
                          widget.journal.reviewFor(_current!) != null ||
                          _previous!.occurrences.any(
                            widget.journal.skipped.contains,
                          ))) {
                    setState(() => _error = context.strings.sleepEntryChanged);
                    return;
                  }
                  final id = _confirmed
                      ? _initialId
                      : _separate
                      ? _event!.occurrenceId
                      : _session?.id ?? _initialId;
                  setState(() => _saving = true);
                  try {
                    await widget.journal.saveEntry(
                      SleepEntry(
                        occurrenceId: id,
                        occurrences: _manual
                            ? const []
                            : _separate
                            ? [_event!.occurrenceId]
                            : _session?.occurrences ?? [_initialId],
                        separate: _separate,
                        bedSource: !_bedTouched && _originalBedSource != null
                            ? _originalBedSource!
                            : _bedEdited
                            ? 'manual'
                            : _session?.bedtimeCandidate == null
                            ? 'habit'
                            : 'alarm_setup',
                        wakeSource: _manual || _wakeEdited ? 'manual' : 'alarm',
                        wokeAt: _wakeAt,
                        bedAt: bedAt,
                        sleepQuality: _sleep!,
                        wakeQuality: _wake!,
                      ),
                      base: id == _initialId
                          ? _base
                          : (entry: null, comment: null),
                      comment: _comment.text == (_base.comment ?? '')
                          ? null
                          : _comment.text,
                      firstEstimate: _confirmed
                          ? null
                          : {
                              'bedtimeCandidate': _session
                                  ?.bedtimeCandidate
                                  ?.millisecondsSinceEpoch,
                              'fallingAsleepMinutes':
                                  widget.journal.fallingAsleepMinutes,
                              'source': _manual
                                  ? 'manual'
                                  : _session?.bedtimeCandidate == null
                                  ? 'habit'
                                  : 'alarm_setup',
                              'wakeAt': (_event?.at ?? _wakeAt)
                                  .millisecondsSinceEpoch,
                            },
                    );
                    if (context.mounted) Navigator.pop(context);
                  } on SleepReviewConflict {
                    await widget.journal.refreshSyncedReviews();
                    if (mounted) {
                      setState(() {
                        _saving = false;
                        _error = context.strings.sleepEntryChanged;
                      });
                    }
                  } catch (_) {
                    if (mounted) {
                      setState(() {
                        _saving = false;
                        _error = context.strings.couldntSaveTheRatingTryAgain;
                      });
                    }
                  }
                },
          child: Text(context.strings.saveRating),
        ),
      ],
    ),
  );
}
