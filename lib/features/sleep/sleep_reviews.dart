import 'package:flutter/material.dart';

import '../../app/alarm_controller.dart';
import '../../l10n/strings.dart';
import '../../models/alarm.dart';
import '../../models/sleep_entry.dart';
import '../../models/sleep_session.dart';
import '../../services/local_database.dart';
import '../../services/sleep_journal.dart';
import '../../widgets/time_composer.dart';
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
      // Include surrounding alarms in the chain and the preceding setup even
      // when the user asks for an older date than the home screen can see.
      final until = DateTime(day.year, day.month, day.day + 1);
      final events = await controller.storage.eventsBetween(
        day.subtract(const Duration(hours: 39)),
        until.add(const Duration(hours: 3)),
      );
      if (!context.mounted) return;
      final sessions = SleepSession.fromEvents(
        events,
        separateOccurrences: journal.entries
            .where((e) => e.separate)
            .map((e) => e.occurrenceId)
            .toSet(),
      ).where((s) => DateUtils.isSameDay(s.lastEvent.at, day)).toList();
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
      final existing = journal.entries
          .where(
            (e) =>
                e.occurrenceId == selected.id ||
                selected.occurrences.any(e.occurrences.contains),
          )
          .firstOrNull;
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

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(context.strings.sleepDiary)),
    body: AnimatedBuilder(
      animation: Listenable.merge([journal, controller]),
      builder: (context, _) {
        final sessions = SleepSession.fromEvents(
          controller.sleepEvents,
          separateOccurrences: journal.entries
              .where((e) => e.separate)
              .map((e) => e.occurrenceId)
              .toSet(),
        );
        final rows =
            <({SleepSession? session, SleepEntry? entry, DateTime at})>[];
        final saved = <String>{};
        final byOccurrence = <String, SleepEntry>{
          for (final entry in journal.entries) ...{
            entry.occurrenceId: entry,
            for (final id in entry.occurrences) id: entry,
          },
        };
        for (final session in sessions) {
          final entry =
              byOccurrence[session.id] ??
              session.occurrences
                  .map((id) => byOccurrence[id])
                  .whereType<SleepEntry>()
                  .firstOrNull;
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
        final pending = sessions
            .where((s) => !s.occurrences.any(journal.reported))
            .toList();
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
                    if (rows.isNotEmpty)
                      Text(context.strings.chooseADateToRateYourSleep),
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
                      title: Text(
                        '${sleepDateLabel(row.at)} · ${clockLabel(TimeOfDay.fromDateTime(row.at))}',
                      ),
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
                            : context.strings.unrated,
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
