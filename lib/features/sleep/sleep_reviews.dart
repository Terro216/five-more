import 'package:flutter/material.dart';

import '../../app/alarm_controller.dart';
import '../../l10n/strings.dart';
import '../../models/alarm.dart';
import '../../models/sleep_entry.dart';
import '../../models/sleep_session.dart';
import '../../services/local_database.dart';
import '../../services/sleep_journal.dart';
import 'sleep_review.dart';

/// Reviews are chosen by date. Saving one never opens the next automatically.
class SleepReviews extends StatelessWidget {
  const SleepReviews({
    super.key,
    required this.journal,
    required this.controller,
  });
  final SleepJournal journal;
  final AlarmController controller;

  Future<void> _findWake(BuildContext context) async {
    final now = controller.now;
    final day = await showDatePicker(
      context: context,
      firstDate: DateTime(1970),
      lastDate: now,
      currentDate: now,
      initialDate: now,
      helpText: context.strings.olderSleepReviews,
    );
    if (day == null || !context.mounted) return;
    try {
      // Include a preceding proposal (6 h), its full chain (3 h) and
      // possible bedtime setup (36 h), including across midnight.
      final until = DateTime(day.year, day.month, day.day + 1);
      final events = await controller.storage.eventsBetween(
        day.subtract(const Duration(hours: 45)),
        until.add(const Duration(hours: 3)),
      );
      if (!context.mounted) return;
      final archiveSessions = journal.sessionsFor(events);
      final sessions = archiveSessions
          .where((s) => DateUtils.isSameDay(s.lastEvent.at, day))
          .toList();
      if (sessions.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.strings.noWakeUpsOnDate)),
        );
        return;
      }
      final selected = await showModalBottomSheet<SleepSession>(
        context: context,
        useSafeArea: true,
        builder: (context) => SafeArea(
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: sessions.length,
            itemBuilder: (context, index) {
              final item = sessions[index];
              return ListTile(
                title: Text(appDateTime(item.lastEvent.at)),
                onTap: () => Navigator.pop(context, item),
              );
            },
          ),
        ),
      );
      if (selected == null || !context.mounted) return;
      final existing = journal.reviewFor(selected);
      if (existing != null && existing.occurrenceId.startsWith('manual:')) {
        await openSleepWithoutAlarm(
          context,
          journal,
          controller,
          entry: existing,
        );
        return;
      }
      final session = existing == null
          ? selected
          : SleepSession(
              id: existing.occurrenceId,
              occurrences: existing.occurrences,
              lastEvent: selected.lastEvent,
            );
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => SleepReview(
            journal: journal,
            controller: controller,
            event: session.lastEvent,
            session: session,
            archiveSessions: archiveSessions,
          ),
        ),
      );
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.strings.historyRefreshError)),
        );
      }
    }
  }

  Widget _savedTitle(BuildContext context, SleepEntry entry) {
    final bed = entry.bedAt.toLocal(), wake = entry.wokeAt.toLocal();
    final dates = DateUtils.isSameDay(bed, wake)
        ? appDate(wake)
        : '${appDate(bed)} – ${appDate(wake)}';
    final interval =
        '${appClock(bed.hour, bed.minute)} – ${appClock(wake.hour, wake.minute)}';
    // Measure elapsed time, not the difference between clock readings on
    // separate dates. The two endpoints may straddle a daylight-saving change.
    final elapsed = wake.difference(bed);
    final duration = appDuration(
      (elapsed.inMilliseconds / Duration.millisecondsPerMinute).ceil(),
    );
    final estimated =
        entry.bedSource != 'manual' || entry.wakeSource != 'manual';
    final separator =
        MediaQuery.textScalerOf(context).scale(320) >
            MediaQuery.sizeOf(context).width
        ? '\n'
        : ' · ';
    final label = estimated
        ? context.strings.sleepApproximateDuration(duration)
        : duration;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(dates, style: Theme.of(context).textTheme.bodySmall),
        Text(elapsed > Duration.zero ? '$interval$separator$label' : interval),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(context.strings.sleepDiary)),
    body: AnimatedBuilder(
      animation: Listenable.merge([journal, controller]),
      builder: (context, _) {
        final sessions = journal.sessionsFor(controller.sleepEvents);
        final rows =
            <({SleepSession? session, SleepEntry? entry, DateTime at})>[];
        final saved = <String>{};
        final pending = <SleepSession>[];
        for (final session in sessions) {
          final entry = journal.reviewFor(session);
          if (entry == null &&
              !session.occurrences.any(journal.skipped.contains)) {
            pending.add(session);
          }
          // Manual reviews have their own editor and remain in the saved list.
          if (entry?.occurrenceId.startsWith('manual:') == true) continue;
          if (entry != null && !saved.add(entry.occurrenceId)) continue;
          rows.add((
            at: entry?.wokeAt ?? session.lastEvent.at,
            session: entry == null
                ? session
                : SleepSession(
                    id: entry.occurrenceId,
                    occurrences: entry.occurrences,
                    lastEvent: session.lastEvent,
                  ),
            entry: entry,
          ));
        }
        for (final entry in journal.entries.where(
          (e) => !saved.contains(e.occurrenceId),
        )) {
          rows.add((
            at: entry.wokeAt,
            session: entry.occurrenceId.startsWith('manual:')
                ? null
                : SleepSession(
                    id: entry.occurrenceId,
                    occurrences: entry.occurrences,
                    lastEvent: AlarmEvent(
                      eventId: 'review:${entry.occurrenceId}',
                      alarmId: 'history',
                      occurrenceId: entry.occurrenceId,
                      type: 'dismissed',
                      at: entry.wokeAt,
                    ),
                  ),
            entry: entry,
          ));
        }
        rows.sort((a, b) => b.at.compareTo(a.at));
        return SafeArea(
          top: false,
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(24, 24, 24, 0),
                sliver: SliverList.list(
                  children: [
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton.icon(
                        key: const ValueKey('add-sleep-without-alarm'),
                        icon: const Icon(Icons.add_rounded),
                        label: Text(context.strings.sleepWithoutAlarm),
                        onPressed: journal.ready
                            ? () => openSleepWithoutAlarm(
                                context,
                                journal,
                                controller,
                              )
                            : null,
                      ),
                    ),
                    if (usesSqlite)
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: TextButton.icon(
                          icon: const Icon(Icons.calendar_today_outlined),
                          label: Text(context.strings.olderSleepReviews),
                          onPressed: journal.ready
                              ? () => _findWake(context)
                              : null,
                        ),
                      ),
                    if (pending.isNotEmpty)
                      TextButton(
                        onPressed: () async {
                          try {
                            await journal.skipAll(
                              pending.expand((s) => s.occurrences),
                            );
                          } catch (_) {
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    context.strings.couldntSaveTryAgain,
                                  ),
                                ),
                              );
                            }
                          }
                        },
                        child: Text(
                          context.strings.skipAllUnrated(pending.length),
                        ),
                      ),
                    if (rows.isEmpty)
                      Padding(
                        padding: EdgeInsets.symmetric(vertical: 24),
                        child: Text(context.strings.sleepDiaryEmpty),
                      ),
                  ],
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
                sliver: SliverList.builder(
                  itemCount: rows.length,
                  itemBuilder: (context, index) {
                    final row = rows[index];
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: row.entry == null
                          ? Text(appDateTime(row.at))
                          : _savedTitle(context, row.entry!),
                      subtitle: Text(
                        row.entry != null
                            ? context.strings.sleepRatingsSummary(
                                row.entry!.sleepQuality ?? '—',
                                row.entry!.wakeQuality ?? '—',
                                journal.comments[row.entry!.occurrenceId] ==
                                        null
                                    ? ''
                                    : '\n${journal.comments[row.entry!.occurrenceId]}',
                              )
                            : row.session!.occurrences.any(journal.reported)
                            ? context.strings.ratingSkipped
                            : [
                                context.strings.unrated,
                                if (row.session!.occurrences.length > 1)
                                  context.strings.alarmCountSuffix(
                                    row.session!.occurrences.length,
                                  ),
                              ].join(),
                      ),
                      trailing: Icon(
                        row.entry == null
                            ? Icons.rate_review_outlined
                            : Icons.edit_outlined,
                      ),
                      onTap: row.session == null
                          ? () => openSleepWithoutAlarm(
                              context,
                              journal,
                              controller,
                              entry: row.entry,
                            )
                          : () => Navigator.push(
                              context,
                              MaterialPageRoute<void>(
                                builder: (_) => SleepReview(
                                  journal: journal,
                                  controller: controller,
                                  event: row.session!.lastEvent,
                                  session: row.session,
                                ),
                              ),
                            ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    ),
  );
}
