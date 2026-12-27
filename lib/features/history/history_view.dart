import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../../l10n/strings.dart';
import '../../models/alarm.dart';
import '../../models/morning_stats.dart';
import '../../models/sleep_entry.dart';
import '../../services/local_database.dart';
import '../../services/sleep_journal.dart';
import '../../services/sync_service.dart';
import '../sleep/sleep_goals_editor.dart';
import 'history_plot.dart';

export '../../models/morning_stats.dart' show MorningStats;

class HistoryView extends StatefulWidget {
  const HistoryView({
    super.key,
    required this.events,
    required this.journal,
    required this.now,
    this.archive = false,
    this.sync,
  });
  final List<AlarmEvent> events;
  final SleepJournal journal;
  final DateTime now;
  final bool archive;
  final SyncService? sync;
  @override
  State<HistoryView> createState() => _HistoryViewState();
}

class _HistoryViewState extends State<HistoryView> {
  int _days = 30, _limit = 50, _requestId = 0;
  DateTimeRange? _range;
  List<AlarmEvent>? _local;
  MorningStats? _stats;
  bool _localMore = false;
  int _revision = -1, _remoteCount = 0, _epoch = -1;
  String? _loadedPeriod;
  (String, String?)? _identity;
  Map<String, dynamic>? _summary;
  bool _legacy = false, _zoneFallback = false, _hasRemoteHistory = false;
  bool _loading = false, _olderLoading = false, _more = false, _cached = false;
  int? _beforeAt;
  DateTime? _cachedAt;
  String? _beforeId, _error;

  DateTime get _from =>
      _range?.start ??
      (_days == 0
          ? DateTime.fromMillisecondsSinceEpoch(0)
          : DateTime(
              widget.now.year,
              widget.now.month,
              widget.now.day - _days + 1,
            ));
  DateTime get _until => _range == null
      ? DateTime(widget.now.year, widget.now.month, widget.now.day + 1)
      : DateTime(_range!.end.year, _range!.end.month, _range!.end.day + 1);
  SyncService get _sync => widget.sync ?? SyncService.instance;
  bool get _cloud => widget.archive && _sync.enabled && _sync.signedIn;
  String get _periodKey =>
      '${_from.millisecondsSinceEpoch}:${_until.millisecondsSinceEpoch}';
  @override
  void initState() {
    super.initState();
    _sync.addListener(_syncChanged);
    if (widget.archive) unawaited(_refresh());
  }

  void _syncChanged() {
    if (widget.archive &&
        (_identity != _account ||
            (!_sync.busy &&
                (_epoch != _sync.historyEpoch ||
                    _revision != LocalDatabase.instance.historyRevision)))) {
      unawaited(_refresh());
    }
  }

  @override
  void dispose() {
    _sync.removeListener(_syncChanged);
    super.dispose();
  }

  @override
  void didUpdateWidget(HistoryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sync != widget.sync) {
      (oldWidget.sync ?? SyncService.instance).removeListener(_syncChanged);
      _sync.addListener(_syncChanged);
    }
    if (widget.archive &&
        (_loadedPeriod != _periodKey ||
            _revision != LocalDatabase.instance.historyRevision ||
            _identity != _account)) {
      unawaited(_refresh());
    }
  }

  (String, String?)? get _account =>
      _cloud ? (_sync.endpoint, _sync.accountId) : null;

  Future<void> _refresh({bool force = false}) async {
    if (force) _sync.invalidateHistoryCache();
    final request = ++_requestId;
    final from = _from, until = _until, key = _periodKey;
    _loadedPeriod = key;
    _revision = LocalDatabase.instance.historyRevision;
    _identity = _account;
    _epoch = _sync.historyEpoch;
    setState(() {
      _loading = true;
      _error = null;
      _summary = null;
      _legacy = false;
      _zoneFallback = false;
      _cached = false;
      _cachedAt = null;
      _localMore = false;
      _remoteCount = 0;
      _more = false;
      _olderLoading = false;
      _beforeAt = null;
      _beforeId = null;
      _local = null;
      _stats = null;
      _limit = 50;
    });
    try {
      if (usesSqlite) {
        await _readPage(request, from, until, first: true);
        if (!mounted || request != _requestId) return;
      }
      // Graphs use the complete period, independently of event-list paging.
      // Keep local rows usable if either request fails.
      await Future.wait<Object?>([
        if (usesSqlite) _localArchive(request, from, until),
        if (_cloud) _cloudSummary(request, from, until, key),
        if (_cloud && !usesSqlite) _loadPage(request, from, until),
      ]);
    } catch (_) {
      if (mounted && request == _requestId) {
        setState(() => _error = appStrings.historyRefreshError);
      }
    } finally {
      if (mounted && request == _requestId) setState(() => _loading = false);
    }
  }

  Future<void> _localArchive(int request, DateTime from, DateTime until) async {
    final db = LocalDatabase.instance;
    final revision = db.archiveRevision;
    final imported =
        await db.setting('sync_cursor') != null ||
        await db.setting('detached_history') != null;
    if (!mounted || request != _requestId) return;
    _hasRemoteHistory = imported;
    await _readStats(request, from, until);
    if (!mounted || request != _requestId || !_cloud) return;
    await _loadPage(request, from, until);
    if (!mounted ||
        request != _requestId ||
        revision == LocalDatabase.instance.archiveRevision) {
      return;
    }
    await _readPage(request, from, until, first: true);
    await _readStats(request, from, until);
  }

  Future<void> _readStats(int request, DateTime from, DateTime until) async {
    final stats = await LocalDatabase.instance.morningStats(
      from,
      until,
      active: () => mounted && request == _requestId,
    );
    if (mounted && request == _requestId && stats != null) {
      setState(() => _stats = stats);
    }
  }

  Future<void> _readPage(
    int request,
    DateTime from,
    DateTime until, {
    bool first = false,
  }) async {
    const count = 50;
    final window = <AlarmEvent>[];
    var before = first ? null : _local?.lastOrNull;
    var more = false;
    do {
      final page = await LocalDatabase.instance.records(
        'event',
        from: from,
        until: until,
        beforeAt: before?.at.millisecondsSinceEpoch,
        beforeId: before?.eventId,
        limit: count + 1,
      );
      if (!mounted || request != _requestId) return;
      window.addAll(page.take(count).map(AlarmEvent.fromJson));
      more = page.length > count;
      before = window.lastOrNull;
    } while (first && more && window.length < _limit);
    setState(() {
      if (first) _local = [];
      (_local ??= []).addAll(window);
      _localMore = more;
    });
  }

  Future<void> _cloudSummary(
    int request,
    DateTime from,
    DateTime until,
    String key,
  ) async {
    final accountId = _sync.accountId, endpoint = _sync.endpoint;
    bool active() =>
        mounted &&
        request == _requestId &&
        _cloud &&
        _sync.accountId == accountId &&
        _sync.endpoint == endpoint;
    final db = LocalDatabase.instance;
    final zone = await _sync.historyTimeZone();
    if (!active()) return;
    if (zone.isEmpty && hasOffsetChange(from, until)) {
      // A single offset cannot place events on the right civil dates.
      setState(() => _zoneFallback = true);
      return;
    }
    final cache = await db.setting('history_summary');
    if (!active()) return;
    if (cache?['period'] == key &&
        cache?['timeZone'] == zone &&
        cache?['summary']?['summaryVersion'] == 2 &&
        cache?['accountId'] == accountId &&
        cache?['endpoint'] == endpoint) {
      setState(() {
        _summary = Map<String, dynamic>.from(cache!['summary'] as Map);
        _cached = true;
        _cachedAt = parseTimestamp(cache['cachedAt']);
      });
    }
    final summary = await _sync.summary(from, until, timeZone: zone);
    if (!active()) return;
    if (summary['summaryVersion'] != 2) {
      // Older servers only look back 24 h. Keep the local calculation.
      setState(() {
        _summary = null;
        _legacy = true;
        _cached = false;
      });
      return;
    }
    setState(() {
      _summary = summary;
      _cached = false;
    });
    await db.setSetting('history_summary', {
      'period': key,
      'timeZone': zone,
      'accountId': accountId,
      'endpoint': endpoint,
      'summary': summary,
      'cachedAt': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<bool> _loadPage(int request, DateTime from, DateTime until) async {
    final account = _account;
    final page = await _sync.history(
      from,
      until,
      beforeAt: _beforeAt,
      beforeId: _beforeId,
    );
    if (!mounted ||
        request != _requestId ||
        account == null ||
        account != _account) {
      return false;
    }
    final records = (page['records'] as List)
        .map((r) => Map<String, dynamic>.from(r as Map))
        .toList();
    if (records.isNotEmpty) {
      await LocalDatabase.instance.receivePage(records, fromHistory: true);
      if (!mounted || request != _requestId || account != _account) {
        return false;
      }
      _remoteCount += records.length;
      _beforeAt = records.last['at'] as int;
      _beforeId = records.last['id'] as String;
    }
    _more = page['more'] == true && records.isNotEmpty;
    final cursor = _local?.lastOrNull;
    if (cursor == null || records.isEmpty) return false;
    final newest = records.first;
    final at = newest['at'] as int;
    return at > cursor.at.millisecondsSinceEpoch ||
        (at == cursor.at.millisecondsSinceEpoch &&
            (newest['id'] as String).compareTo(cursor.eventId) > 0);
  }

  Future<void> _older() async {
    if (_olderLoading || _loading) return;
    setState(() => _olderLoading = true);
    final request = _requestId;
    var overlaps = false;
    final revision = LocalDatabase.instance.archiveRevision;
    try {
      if (_more && _remoteCount <= _limit + 50 && _account == _identity) {
        try {
          overlaps = await _loadPage(request, _from, _until);
          if (mounted &&
              request == _requestId &&
              _error == appStrings.olderEventsHaventLoadedYetTryAgain) {
            setState(() => _error = null);
          }
        } catch (_) {
          if (mounted && request == _requestId) {
            setState(
              () => _error = appStrings.olderEventsHaventLoadedYetTryAgain,
            );
          }
          // The local archive stays pageable when the network drops.
        }
      }
      if (!mounted || request != _requestId) return;
      final changed = revision != LocalDatabase.instance.archiveRevision;
      // A late download can fill a hole above the local cursor. Rebase the
      // visible window only after such a merge, then resume keyset paging.
      _limit += 50;
      if (_local != null) {
        await _readPage(request, _from, _until, first: changed && overlaps);
        if (changed) await _readStats(request, _from, _until);
      }
    } catch (_) {
      if (mounted && request == _requestId) {
        setState(() => _error = appStrings.olderEventsHaventLoadedYetTryAgain);
      }
    } finally {
      if (mounted && request == _requestId) {
        setState(() => _olderLoading = false);
      }
    }
  }

  void _select(int days) {
    setState(() {
      _days = days;
      _range = null;
      _limit = 50;
    });
    if (widget.archive) unawaited(_refresh());
  }

  List<ChartPoint> _daily(List<dynamic> rows, String field) => rows.map((raw) {
    final row = raw as Map;
    final day = DateTime.parse(row['day'] as String);
    return (
      day: day,
      label: appStrings.daySamples(appDate(day), row['samples'] as int),
      value: (row[field] as num).toDouble(),
    );
  }).toList();

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.journal,
    builder: (context, _) {
      final cutoff = _from, until = _until;
      final events =
          _local ??
          (widget.events
              .where(
                (e) =>
                    !e.alarmId.startsWith('preview:') &&
                    !e.at.isBefore(cutoff) &&
                    e.at.isBefore(until),
              )
              .toList()
            ..sort((a, b) => b.at.compareTo(a.at)));
      final stats =
          _stats ?? MorningStats(widget.events, from: cutoff, until: until);
      final sleep =
          widget.journal.entries
              .where(
                (e) => !e.wokeAt.isBefore(cutoff) && e.wokeAt.isBefore(until),
              )
              .toList()
            ..sort((a, b) {
              final order = a.wokeAt.compareTo(b.wokeAt);
              return order == 0
                  ? a.occurrenceId.compareTo(b.occurrenceId)
                  : order;
            });

      final summary = _identity != null && _account == _identity
          ? _summary
          : null;
      final ready =
          !widget.archive || !usesSqlite || _stats != null || summary != null;
      final snoozes = summary?['snoozes'] as int? ?? stats.snoozes;
      final unfinished = summary?['unfinished'] as int? ?? stats.unfinished;
      final unlinked = summary?['unlinked'] as int? ?? stats.unlinked;
      final samples = summary == null
          ? stats.wakeMinutes.length
          : (summary['wakeDays'] as List).fold<int>(
              0,
              (n, r) => n + (r['samples'] as int),
            );
      final minutes = summary == null
          ? stats.snoozedMinutes
          : summary['snoozedMinutes'] as int?;
      final median = summary == null
          ? stats.medianWakeMinutes
          : summary['medianWakeMinutes'] as num?;
      final outcomes = summary == null
          ? stats.outcomes
          : (summary['outcomes'] as List).cast<int>();
      final snoozeDays = summary == null
          ? stats.snoozeDays
          : {
              for (final raw in summary['snoozeDays'] as List)
                DateTime.parse(raw['day'] as String): (raw['value'] as num)
                    .toDouble(),
            };
      final origin = summary == null
          ? stats.firstEvent
          : parseTimestamp(summary['firstEvent']);
      final first = _days == 0 && _range == null
          ? calendarDay(
              origin ??
                  (snoozeDays.keys.toList()..sort()).firstOrNull ??
                  DateTime(until.year, until.month, until.day - 1),
            )
          : cutoff;
      final span = max(1, calendarDistance(until, first));
      final bucketDays = max(1, (span / 14).ceil());
      final buckets = <DateTime, double>{
        for (var i = 0; i < span; i += bucketDays)
          DateTime(first.year, first.month, first.day + i): 0,
      };
      for (final row in snoozeDays.entries) {
        final index = calendarDistance(row.key, first) ~/ bucketDays;
        final day = DateTime(
          first.year,
          first.month,
          first.day + index * bucketDays,
        );
        if (buckets.containsKey(day)) buckets[day] = buckets[day]! + row.value;
      }
      String bucketLabel(DateTime day) {
        final end = DateTime(
          day.year,
          day.month,
          day.day + min<int>(bucketDays, calendarDistance(until, day)) - 1,
        );
        return day == end ? appDate(day) : '${appDate(day)} – ${appDate(end)}';
      }

      final wakePoints = summary == null
          ? [
              for (final day in (stats.wakeDays.keys.toList()..sort()))
                (
                  day: day,
                  label: appStrings.daySamples(
                    appDate(day),
                    stats.wakeSamples[day]!,
                  ),
                  value: stats.wakeDays[day]!,
                ),
            ]
          : _daily(summary['wakeDays'] as List, 'value');
      final remoteSleep = summary?['sleepDays'] as List?;
      final usePhoneSleep =
          remoteSleep == null || (remoteSleep.isEmpty && sleep.isNotEmpty);
      final durationGoal = widget.journal.goals.durationMinutes;
      final episodes = usePhoneSleep
          ? [
              for (final e in sleep)
                if (e.hours > 0 && e.hours <= 48)
                  (
                    at: e.wokeAt.toLocal(),
                    hours: e.hours,
                    quality: e.sleepQuality,
                    ease: e.wakeQuality,
                  ),
            ]
          : [
              for (final row in remoteSleep)
                (
                  at: parseTimestamp(row['at'])!,
                  hours: (row['hours'] as num).toDouble(),
                  quality: SleepEntry.rating(row['sleepQuality']),
                  ease: SleepEntry.rating(row['wakeQuality']),
                ),
            ];
      final sleepPoints = [
        for (final e in episodes)
          (day: e.at, label: appDateTime(e.at), value: e.hours),
      ];
      List<ChartPoint> ratings(bool quality) => [
        for (final e in episodes)
          if ((quality ? e.quality : e.ease) case final int value)
            (day: e.at, label: appDateTime(e.at), value: value.toDouble()),
      ];
      final strings = context.strings;
      final iosPossible =
          Theme.of(context).platform == TargetPlatform.iOS ||
          _cloud ||
          _hasRemoteHistory ||
          _sync.historyBound;
      Widget note(String text) => Text(
        text,
        style: TextStyle(color: context.palette.muted, fontSize: 13),
      );
      return CustomScrollView(
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
            sliver: SliverList.list(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        context.strings.yourMornings,
                        style: AppTypography.heading,
                      ),
                    ),
                    if (widget.archive)
                      IconButton(
                        onPressed: _loading
                            ? null
                            : () => _refresh(force: true),
                        icon: const Icon(Icons.refresh),
                        tooltip: context.strings.refreshHistory,
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    ...[7, 30, 90, 0].map(
                      (days) => ChoiceChip(
                        label: Text(
                          days == 0
                              ? context.strings.allTime
                              : context.strings.days(days),
                        ),
                        selected: _range == null && _days == days,
                        onSelected: (_) => _select(days),
                      ),
                    ),
                    ActionChip(
                      label: Text(
                        _range == null
                            ? context.strings.dateRange
                            : '${appDate(_range!.start)} – ${appDate(_range!.end)}',
                      ),
                      onPressed: () async {
                        final range = await showDateRangePicker(
                          context: context,
                          firstDate: DateTime(2020),
                          lastDate: widget.now,
                          initialDateRange: _range,
                        );
                        if (range != null && mounted) {
                          setState(() {
                            _range = range;
                            _limit = 50;
                          });
                          if (widget.archive) unawaited(_refresh());
                        }
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (_loading) const LinearProgressIndicator(),
                if (_error != null)
                  Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                Text(
                  summary == null
                      ? context.strings.historySavedOnThisPhone
                      : _cached
                      ? [
                          context
                              .strings
                              .savedSummaryFromTheServerRefreshUnavailable,
                          if (_cachedAt != null) appDateTime(_cachedAt!),
                        ].join(' · ')
                      : context.strings.syncedChartScope,
                  style: TextStyle(color: context.palette.muted, fontSize: 12),
                ),
                if ((_stats, summary?['eventCount']) case (
                  final local?,
                  final int count,
                ))
                  note(
                    local.eventCount == count
                        ? strings.matchingEventCounts(count)
                        : strings.archiveCoverage(local.eventCount, count),
                  ),
                if (_legacy) note(strings.olderSummary),
                if (_zoneFallback) note(strings.missingTimeZone),
                if (summary == null &&
                    (_cloud ||
                        _hasRemoteHistory ||
                        _sync.historyBound ||
                        _sync.sessionExpired))
                  note(strings.partialArchive),
                note(strings.historyDates),
                const SizedBox(height: 24),
                if (ready && unlinked > 0)
                  note(strings.unlinkedEvents(unlinked)),
                if (ready && unfinished > 0)
                  note(strings.unfinishedEvents(unfinished)),
                if (!ready)
                  const SizedBox.shrink()
                else if (outcomes.every((n) => n == 0) &&
                    snoozes == 0 &&
                    unfinished == 0 &&
                    unlinked == 0)
                  Text(
                    context.strings.noMorningEventsYet,
                    style: TextStyle(color: context.palette.muted),
                  )
                else ...[
                  _heading(
                    context.strings.snooze,
                    minutes == null
                        ? context.strings.inTheSelectedPeriod(snoozes)
                        : snoozes == 0
                        ? strings.zeroSnoozes
                        : context.strings.snoozeTotals(snoozes, minutes),
                  ),
                  if (minutes == null) note(strings.incompleteSnoozes),
                  if (snoozes > 0)
                    DataPlot(
                      points: buckets.entries
                          .map(
                            (e) => (
                              day: e.key,
                              label: bucketLabel(e.key),
                              value: e.value,
                            ),
                          )
                          .toList(),
                      unit: context.strings.snoozes,
                      bars: true,
                      lastDay: DateTime(until.year, until.month, until.day - 1),
                      color: context.palette.morning,
                    ),
                  if (bucketDays > 1 && snoozes > 0)
                    Text(
                      context.strings.daysPerBar(bucketDays),
                      style: TextStyle(
                        color: context.palette.muted,
                        fontSize: 12,
                      ),
                    ),
                  const SizedBox(height: 24),
                  _heading(
                    context.strings.howAlarmsEnded,
                    context.strings.byWakeUp,
                  ),
                  _outcomes(outcomes),
                  if (iosPossible) note(strings.platformOutcomes),
                  if ((_stats != null || !widget.archive) &&
                      stats.normal + stats.challenge > 0) ...[
                    const SizedBox(height: 8),
                    Text(
                      context.strings.localDismissals(
                        stats.normal,
                        stats.challenge,
                      ),
                      style: TextStyle(
                        color: context.palette.muted,
                        fontSize: 12,
                      ),
                    ),
                  ],
                  const SizedBox(height: 24),
                  _heading(
                    context.strings.timeToDismiss,
                    context.strings.dailyAverageStandardDismissal,
                  ),
                  note(strings.dismissalCoverage(samples, outcomes[0])),
                  if (iosPossible) note(strings.iosTiming),
                  if (median != null)
                    Text(context.strings.medianDismissal(chartDecimal(median))),

                  if (wakePoints.isEmpty)
                    Text(
                      context.strings.noDismissalTimeSamples,
                      style: TextStyle(color: context.palette.muted),
                    )
                  else
                    DataPlot(
                      points: wakePoints,
                      unit: context.strings.min,
                      color: context.palette.green,
                    ),
                ],
                const SizedBox(height: 28),
                _heading(
                  context.strings.sleepAndWellBeing,
                  context.strings.estimatedSleepAndYourRatings,
                ),
                _goals(sleep, cutoff, until),
                if (summary != null)
                  note(
                    usePhoneSleep
                        ? strings.sleepFromPhone
                        : _cached
                        ? strings.cachedSleep
                        : strings.syncedSleep,
                  ),
                if (sleepPoints.isEmpty) ...[
                  if (durationGoal != null)
                    Text(
                      '${strings.targetDuration} · ${appDuration(durationGoal)}',
                    ),
                  note(
                    durationGoal == null
                        ? strings.noSleepRatingsYet
                        : strings.noRatingsToCompareYet,
                  ),
                ] else ...[
                  Text(
                    strings.sleepDuration,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  DataPlot(
                    points: sleepPoints,
                    unit: strings.hrEstimatedSleep,
                    color: context.palette.blue,
                    duration: PlotDuration.hours,
                    target: durationGoal == null ? null : durationGoal / 60,
                    connect: false,
                  ),
                  if (durationGoal != null)
                    note(strings.sleepDurationChartHint),
                  for (final quality in [true, false]) ...[
                    const SizedBox(height: 20),
                    _heading(
                      quality ? strings.sleepQuality : strings.easeOfWaking,
                      quality
                          ? strings.label1Poor5Good
                          : strings.label1Difficult5Easy,
                    ),
                    _ratingPlot(ratings(quality), quality),
                  ],
                ],
                const SizedBox(height: 28),
                _heading(
                  context.strings.events,
                  context.strings.loadedForThisPeriod(
                    min(_limit, events.length),
                  ),
                ),
              ],
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            sliver: SliverList.builder(
              itemCount: min(_limit, events.length),
              itemBuilder: (_, index) {
                final event = events[index];
                return ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    event.type == 'snoozed'
                        ? Icons.snooze_rounded
                        : event.type == 'dismissed'
                        ? Icons.check_rounded
                        : Icons.alarm_rounded,
                    color: context.palette.muted,
                  ),
                  title: Text(
                    event.exitKind == 'challenge'
                        ? context.strings.dismissedAfterTask
                        : event.label,
                  ),
                  subtitle: Text(appDate(event.at)),
                  trailing: Text(appClock(event.at.hour, event.at.minute)),
                );
              },
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 30),
            sliver: SliverList.list(
              children: [
                if (events.length > _limit || _more || _localMore)
                  TextButton(
                    onPressed: _loading || _olderLoading ? null : _older,
                    child: Text(
                      _olderLoading
                          ? context.strings.loading
                          : context.strings.show50More,
                    ),
                  ),
                const SizedBox(height: 16),
                Text(
                  context.strings.practiceSessionsAreExcludedFromHistory,
                  style: TextStyle(color: context.palette.muted, fontSize: 12),
                ),
              ],
            ),
          ),
        ],
      );
    },
  );
  Widget _ratingPlot(List<ChartPoint> points, bool quality) {
    if (points.isEmpty) return Text(context.strings.unrated);
    return DataPlot(
      points: points,
      unit: context.strings.outOfFive,
      color: quality ? context.palette.blue : context.palette.morning,
      ceiling: 5,
      floor: 1,
      connect: false,
    );
  }

  Widget _heading(String title, String subtitle) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
        ),
        Text(
          subtitle,
          style: TextStyle(color: context.palette.muted, fontSize: 12),
        ),
      ],
    ),
  );
  Widget _goals(List<SleepEntry> entries, DateTime from, DateTime until) {
    final goals = widget.journal.goals;
    final eligible = entries
        .where((e) => e.hours > 0 && e.hours <= 48)
        .toList();
    // Period, labels and coverage use the phone calendar. Saved offsets
    // are used only for the comparison with the personal wall-clock goal.
    final dates = eligible.map((e) => calendarDay(e.wokeAt.toLocal())).toSet();
    // Calendar arithmetic keeps the number of missing dates stable across DST.
    final periodStart = _days == 0 && _range == null
        ? (dates.toList()..sort()).firstOrNull ?? until
        : from;
    final periodEnd = DateTime(until.year, until.month, until.day);
    final days = calendarDistance(periodEnd, periodStart);
    final manual = eligible
        .where((e) => e.bedSource == 'manual' || e.wakeSource == 'manual')
        .length;
    final regime = <ChartPoint>[];
    var outside = 0, missing = 0;
    final bedGoal = goals.bedMinute, wakeGoal = goals.wakeMinute;
    // Keep naps out of the usual schedule window without excluding a
    // deviation explicitly allowed by the user.
    final window = max(360, goals.toleranceMinutes ?? 0);
    if (goals.hasSchedule) {
      for (final entry in eligible) {
        final zone = widget.journal.sleepTimezones[entry.occurrenceId];
        final estimate = widget.journal.sleepEstimates[entry.occurrenceId];
        final latency = estimate is Map
            ? estimate['fallingAsleepMinutes'] as int?
            : null;
        final (bedDistance, wakeDistance) = goals.deviations(
          asleep: entry.bedAt,
          awake: entry.wokeAt,
          latency: latency,
          zone: zone is Map ? zone : null,
        );
        // Keep the wake window when both goals exist. A bedtime-only goal
        // uses its own window, without relying on an unrelated wake offset.
        final anchor = wakeGoal == null ? bedDistance : wakeDistance;
        if (anchor != null && anchor > window) {
          outside++;
          continue;
        }
        if ((bedGoal != null && bedDistance == null) ||
            (wakeGoal != null && wakeDistance == null)) {
          missing++;
          continue;
        }
        regime.add((
          day: entry.wokeAt.toLocal(),
          label: appDateTime(entry.wokeAt.toLocal()),
          value: max(bedDistance ?? 0, wakeDistance ?? 0).toDouble(),
        ));
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(appStrings.myGoal),
          subtitle: Text(
            goals.isEmpty
                ? appStrings.optionalOnlyOnThisPhone
                : appStrings.editPersonalGoal,
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute<void>(
              builder: (_) => SleepGoalsEditor(journal: widget.journal),
            ),
          ),
        ),
        if (!goals.isEmpty || eligible.isNotEmpty) ...[
          Text(
            appStrings.ratingCoverage(
              eligible.length,
              manual,
              max(0, days - dates.length),
            ),
            style: TextStyle(color: context.palette.muted, fontSize: 12),
          ),
          Text(
            appStrings.sleepEstimateSources(
              eligible.where((e) => e.bedSource == 'alarm_setup').length,
              eligible.where((e) => e.bedSource == 'habit').length,
              eligible.where((e) => e.bedSource == 'manual').length,
            ),
            style: TextStyle(color: context.palette.muted, fontSize: 12),
          ),
          Text(
            appStrings.sleepEndSources(
              eligible.where((e) => e.wakeSource == 'alarm').length,
              eligible.where((e) => e.wakeSource == 'manual').length,
            ),
            style: TextStyle(color: context.palette.muted, fontSize: 12),
          ),
          if (goals.hasSchedule) ...[
            const SizedBox(height: 16),
            Text(
              [
                if (bedGoal != null)
                  '${appStrings.goToBedAt} ${appClockMinute(bedGoal)}',
                if (wakeGoal != null)
                  '${appStrings.wakeUpAt} ${appClockMinute(wakeGoal)}',
                '±${appDuration(goals.toleranceMinutes!)}',
              ].join(' · '),
            ),
            if (bedGoal != null && wakeGoal != null)
              Text(appStrings.scheduleDeviationDescription)
            else
              Text(
                wakeGoal != null
                    ? appStrings.wakeDeviation
                    : appStrings.bedDeviation,
              ),
            if (regime.isNotEmpty)
              DataPlot(
                points: regime,
                unit: appStrings.min,
                color: context.palette.morning,
                target: goals.toleranceMinutes!.toDouble(),
                duration: PlotDuration.minutes,
                connect: false,
              ),
            Text(
              appStrings.regularityCoverage(
                regime.length,
                outside,
                missing,
                appDuration(window),
              ),
              style: TextStyle(color: context.palette.muted, fontSize: 12),
            ),
            if (bedGoal != null)
              Text(
                appStrings.bedtimeEstimateMethod,
                style: TextStyle(color: context.palette.muted, fontSize: 12),
              ),
          ],
          const SizedBox(height: 24),
        ],
      ],
    );
  }

  Widget _outcomes(List<int> values) {
    final names = [
      appStrings.dismissed,
      appStrings.emergency,
      appStrings.missedTimedOut,
    ];
    final colors = [
      context.palette.green,
      context.palette.morning,
      context.palette.red,
    ];
    final total = values.fold(0, (sum, n) => sum + n);
    return Column(
      children: [
        if (total > 0)
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: Row(
              children: List.generate(
                3,
                (i) => values[i] == 0
                    ? const SizedBox.shrink()
                    : Expanded(
                        flex: values[i],
                        child: Container(height: 20, color: colors[i]),
                      ),
              ),
            ),
          ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 16,
          runSpacing: 8,
          children: List.generate(
            3,
            (i) => Text(
              '${names[i]} · ${values[i]}',
              style: TextStyle(color: colors[i], fontSize: 12),
            ),
          ),
        ),
      ],
    );
  }
}
