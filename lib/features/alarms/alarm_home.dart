import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import '../../app/alarm_controller.dart';
import '../../app/theme.dart';
import '../../l10n/strings.dart';
import '../../models/alarm.dart';
import '../settings/settings_screen.dart';
import '../../services/native_extras.dart';
import '../../services/sleep_journal.dart';
import '../../services/sync_service.dart';
import '../../widgets/time_composer.dart';
import '../challenges/challenge_models.dart';
import '../challenges/challenge_screen.dart';
import '../challenges/phrase_settings.dart';
import '../history/history_view.dart';
import '../sleep/bedtime_screen.dart';
import '../sleep/sleep_review.dart';
import '../sleep/sleep_reviews.dart';
import 'alarm_editor.dart';
import 'alarm_schedule_notice.dart';
import 'device_check_screen.dart';
import 'ringing_screen.dart';

class AlarmHome extends StatefulWidget {
  const AlarmHome({super.key, required this.controller});
  final AlarmController controller;
  @override
  State<AlarmHome> createState() => _AlarmHomeState();
}

class _AlarmHomeState extends State<AlarmHome> with WidgetsBindingObserver {
  final _journal = SleepJournal();
  Timer? _homeClock;
  void _updateClock() {
    _homeClock?.cancel();
    if (_tab != 0) return;
    final now = controller.now;
    _homeClock = Timer(
      Duration(milliseconds: 60000 - now.second * 1000 - now.millisecond),
      () {
        if (!mounted || _tab != 0) return;
        setState(() {});
        _updateClock();
      },
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _updateClock();
    _journal.addListener(_journalChanged);
    SyncService.instance.addListener(_syncChanged);
    unawaited(_journal.load());
    NativeExtras.channel.setMethodCallHandler((call) async {
      if (call.method == 'bedtimeOpened') await _checkBedtimeOpen();
    });
    unawaited(_checkBedtimeOpen());
  }

  void _journalChanged() {
    if (mounted) setState(() {});
  }

  void _syncChanged() {
    if (!SyncService.instance.busy) unawaited(_journal.refreshSyncedReviews());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_checkBedtimeOpen());
      _updateClock();
    } else {
      _homeClock?.cancel();
    }
  }

  Future<void> _checkBedtimeOpen() async {
    try {
      final open = await NativeExtras.call<bool>('takeBedtimeOpen');
      if (open == true && mounted) setState(() => _tab = 2);
    } catch (_) {}
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    NativeExtras.channel.setMethodCallHandler(null);
    _journal.removeListener(_journalChanged);
    SyncService.instance.removeListener(_syncChanged);
    _homeClock?.cancel();
    _journal.dispose();
    super.dispose();
  }

  Future<void> _editTime(Alarm alarm) async {
    TimeOfDay? settingsTime, draft;
    final confirmed = await editClock(
      context,
      TimeOfDay(hour: alarm.hour, minute: alarm.minute),
      now: () => controller.now,
      onSettings: (time) => settingsTime = time,
      onDraftChanged: (time) => draft = time,
      nextAt: (time) => alarm
          .copyWith(hour: time.hour, minute: time.minute, clearOneShotAt: true)
          .nextOccurrence(controller.now),
    );
    if (!mounted) return;
    if (settingsTime != null) {
      await _edit(alarm, settingsTime);
      return;
    }
    final time = confirmed ?? draft;
    if (time == null) return;
    if (confirmed == null &&
        time.hour == alarm.hour &&
        time.minute == alarm.minute) {
      return;
    }
    final result = await controller.saveAlarm(
      alarm.copyWith(
        enabled: confirmed != null,
        hour: time.hour,
        minute: time.minute,
        clearOneShotAt: true,
      ),
      original: alarm,
      preserveEnabled: confirmed == null,
    );
    if (!mounted) return;
    if (result.ok) {
      showScheduledAlarmNotice(context, result, controller.now);
    } else {
      _message(result.error ?? appStrings.couldntChangeTheTime);
    }
  }

  Widget _reviewArchive() => TextButton.icon(
    onPressed: () => Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => SleepReviews(journal: _journal, controller: controller),
      ),
    ),
    icon: const Icon(Icons.history_rounded),
    label: Text(appStrings.sleepDiary),
  );

  Widget _morningReview() {
    final session = _journal.sessionsFor(controller.sleepEvents).lastOrNull;
    final event = session?.lastEvent;
    if (!_journal.ready ||
        controller.snoozedAlarms.any(
          (a) => !a.alarm.id.startsWith('preview:'),
        )) {
      return _reviewArchive();
    }
    if (session == null ||
        event == null ||
        _journal.reviewFor(session) != null ||
        session.occurrences.any(_journal.skipped.contains) ||
        controller.now.difference(event.at) > const Duration(hours: 18)) {
      final today = controller.now;
      final reviewed =
          DateUtils.isSameDay(event?.at, today) ||
          _journal.entries.any((e) => DateUtils.isSameDay(e.wokeAt, today));
      return Wrap(
        alignment: WrapAlignment.center,
        spacing: 8,
        children: [
          if (!reviewed)
            TextButton.icon(
              key: const ValueKey('rate-sleep-without-alarm'),
              icon: const Icon(Icons.bedtime_outlined),
              label: Text(appStrings.howDidYouSleep),
              onPressed: () =>
                  openSleepWithoutAlarm(context, _journal, controller),
            ),
          _reviewArchive(),
        ],
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            appStrings.howDidYouSleep,
            style: TextStyle(fontSize: 22, fontWeight: FontWeight.w600),
          ),
          Text(
            appStrings.sleepReviewSummary(
              sleepDateLabel(event.at),
              clockLabel(TimeOfDay.fromDateTime(event.at)),
              session.occurrences.length > 1
                  ? appStrings.alarmCountSuffix(session.occurrences.length)
                  : '',
            ),
            style: TextStyle(color: context.palette.muted),
          ),
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => SleepReview(
                      journal: _journal,
                      controller: controller,
                      event: event,
                      session: session,
                    ),
                  ),
                ),
                child: Text(appStrings.rateYourMorning),
              ),
              TextButton.icon(
                onPressed: () => setState(() => _tab = 2),
                icon: const Icon(Icons.mic_outlined),
                label: Text(appStrings.recordAMessage),
              ),
              TextButton(
                onPressed: () async {
                  try {
                    await _journal.skipAll(session.occurrences);
                  } catch (_) {
                    if (mounted) {
                      _message(appStrings.couldntSaveTryAgain);
                    }
                  }
                },
                child: Text(appStrings.skip),
              ),
              _reviewArchive(),
            ],
          ),
        ],
      ),
    );
  }

  int _tab = 0;
  ChallengeDifficulty _practiceDifficulty = ChallengeDifficulty.medium;
  AlarmController get controller => widget.controller;

  Future<void> _edit([Alarm? alarm, TimeOfDay? initialTime]) async {
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => AlarmEditor(
          controller: controller,
          alarm: alarm,
          initialTime: initialTime,
        ),
      ),
    );
  }

  void _message(String text) {
    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _toggle(Alarm alarm, bool value) async {
    final active = controller.activeOccurrence(alarm.id);
    if (!value && active != null) {
      await _openWake(active, disableAlarm: true);
      return;
    }
    final result = await controller.setEnabled(alarm, value);
    if (!mounted) return;
    if (!result.ok) {
      _message(result.error ?? appStrings.couldntUpdateTheAlarmLabel);
    } else if (value) {
      showScheduledAlarmNotice(context, result, controller.now);
    } else {
      ScaffoldMessenger.of(context).clearSnackBars();
    }
  }

  Future<void> _openWake(RingingAlarm active, {bool disableAlarm = false}) =>
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => RingingScreen(
            controller: controller,
            ringing: active,
            allowBack: true,
            disableAlarm: disableAlarm,
          ),
        ),
      );

  Future<void> _delete(Alarm alarm) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.strings.deleteThisAlarm),
        content: Text('${alarm.timeLabel} · ${alarm.repeatLabel}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(context.strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(context.strings.delete),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final result = await controller.deleteAlarm(alarm.id);
    if (mounted) {
      _message(
        result.ok
            ? appStrings.alarmDeleted
            : result.error ?? appStrings.couldntDeleteTheAlarm,
      );
    }
  }

  void _checkDevice([Alarm? alarm]) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            DeviceCheckScreen(controller: controller, sourceAlarmId: alarm?.id),
      ),
    );
  }

  void _practice(ChallengeKind kind) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => ChallengeScreen(
          kind: kind,
          difficulty: _practiceDifficulty,
          practice: true,
          onComplete: () => Navigator.of(context).pop(),
          onEmergencyExit: () => Navigator.of(context).pop(),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: controller,
    builder: (context, _) => Scaffold(
      appBar: AppBar(
        title: LayoutBuilder(
          builder: (context, constraints) {
            final showName =
                constraints.maxWidth >=
                42 + MediaQuery.textScalerOf(context).scale(110);
            return Row(
              children: [
                Tooltip(
                  message: context.strings.appName,
                  child: _SunMark(size: 30),
                ),
                if (showName) ...[
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      context.strings.appWordmark,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 23,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -.8,
                      ),
                    ),
                  ),
                ],
              ],
            );
          },
        ),
        actions: [
          IconButton(
            key: const ValueKey('open-settings'),
            tooltip: context.strings.settingsTitle,
            icon: const Icon(Icons.settings_outlined),
            onPressed: () async {
              final evening = await Navigator.push<bool>(
                context,
                MaterialPageRoute(
                  builder: (_) =>
                      SettingsScreen(controller: controller, journal: _journal),
                ),
              );
              if (evening == true && mounted) setState(() => _tab = 2);
            },
          ),
          const SizedBox(width: 8),
        ],
      ),
      floatingActionButton: _tab == 0 && !controller.loading
          ? FloatingActionButton(
              key: const ValueKey('add-alarm'),
              tooltip: context.strings.addAlarm,
              onPressed: controller.storageHealthy ? () => _edit() : null,
              child: const Icon(Icons.add_rounded),
            )
          : null,
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          NavigationBar(
            selectedIndex: _tab,
            onDestinationSelected: (index) {
              setState(() => _tab = index);
              _updateClock();
            },
            destinations: [
              NavigationDestination(
                icon: Icon(Icons.alarm_outlined),
                selectedIcon: Icon(Icons.alarm_rounded),
                label: context.strings.alarmsTab,
              ),
              NavigationDestination(
                icon: Icon(Icons.extension_outlined),
                selectedIcon: Icon(Icons.extension_rounded),
                label: context.strings.challenges,
              ),
              NavigationDestination(
                icon: Icon(Icons.bedtime_outlined),
                selectedIcon: Icon(Icons.bedtime_rounded),
                label: context.strings.bedtimeTab,
              ),
              NavigationDestination(
                icon: Icon(Icons.history_rounded),
                label: context.strings.history,
              ),
            ],
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        bottom: false,
        child: controller.loading
            ? const Center(child: CircularProgressIndicator())
            : Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 700),
                  child: switch (_tab) {
                    0 => _today(),
                    1 => _challenges(),
                    2 => BedtimeScreen(journal: _journal),
                    _ => HistoryView(
                      archive: true,
                      events: controller.events,
                      journal: _journal,
                      now: controller.now,
                    ),
                  },
                ),
              ),
      ),
    ),
  );

  List<Alarm> _sortedAlarms() {
    final alarms = controller.alarms;
    final order = {for (var i = 0; i < alarms.length; i++) alarms[i].id: i};
    return [...alarms]..sort((a, b) {
      final time = (a.hour * 60 + a.minute).compareTo(b.hour * 60 + b.minute);
      return time != 0 ? time : order[a.id]!.compareTo(order[b.id]!);
    });
  }

  Widget _today() {
    final now = controller.now;
    final current = controller.nextAlarm(now);
    final snoozed =
        controller.snoozedAlarms
            .where(
              (a) =>
                  !a.alarm.id.startsWith('preview:') && a.snoozedUntil != null,
            )
            .toList()
          ..sort((a, b) => a.snoozedUntil!.compareTo(b.snoozedUntil!));
    final todaySnoozes = controller.events
        .where(
          (event) =>
              event.type == 'snoozed' &&
              event.at.year == now.year &&
              event.at.month == now.month &&
              event.at.day == now.day,
        )
        .length;
    return RefreshIndicator(
      onRefresh: controller.refreshStatus,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 96),
        children: [
          Text(
            _dayTitle(now),
            style: TextStyle(color: context.palette.muted, fontSize: 13),
          ),
          const SizedBox(height: 14),
          for (final active in snoozed)
            Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: ListTile(
                key: ValueKey('snoozed-${active.alarm.id}'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.snooze_rounded),
                title: Text(
                  controller.isScheduled(active.alarm) &&
                          active.snoozedUntil!.isAfter(now)
                      ? appStrings.alarmSnoozedUntil(
                          clockLabel(
                            TimeOfDay.fromDateTime(active.snoozedUntil!),
                          ),
                        )
                      : controller.scheduleError(active.alarm) ??
                            appStrings.scheduleUnconfirmed,
                  style: TextStyle(
                    color: context.palette.morning,
                    fontSize: 24,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (active.alarm.displayTitle.isNotEmpty)
                      Text(active.alarm.displayTitle),
                    Text(
                      appStrings.minOfSnoozeTimeLeft(active.minutesRemaining),
                    ),
                    Text(appStrings.openAndDismissAlarm),
                  ],
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _openWake(active),
              ),
            ),
          if (current != null && !snoozed.any((a) => a.alarm.id == current.id))
            _nextCard(current, now)
          else if (snoozed.isEmpty)
            _emptyCard(),
          const SizedBox(height: 12),
          _deviceCard(),
          _morningReview(),
          if (controller.error != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: _InfoCard(
                icon: Icons.error_outline_rounded,
                title: appStrings.needsAttention,
                text: controller.error!,
                color: context.palette.red,
              ),
            ),
          if (todaySnoozes > 0)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: _InfoCard(
                icon: Icons.snooze_rounded,
                title: appStrings.snoozesToday(todaySnoozes),
                centered: true,
              ),
            ),
          if (controller.alarms.isNotEmpty) ...[
            const SizedBox(height: 24),
            Row(
              children: [
                Expanded(
                  child: Text(
                    appStrings.myAlarms,
                    style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
                  ),
                ),
                Text(
                  '${controller.alarms.length}',
                  style: TextStyle(color: context.palette.muted),
                ),
              ],
            ),
            const SizedBox(height: 14),
            ...(_sortedAlarms()).map(_alarmCard),
          ],
          if (!controller.device.challengeEnforced)
            Padding(
              padding: EdgeInsets.only(top: 14),
              child: _InfoCard(
                icon: Icons.phone_iphone_rounded,
                title: appStrings.alarmsOnIphone,
                text: appStrings.iosSystemStopExplanation,
              ),
            ),
        ],
      ),
    );
  }

  Widget _nextCard(Alarm alarm, DateTime now) {
    final nextAt = controller.nextTime(alarm, now);
    final left = alarmCountdown(nextAt, now);
    final time = Text(
      appClock(nextAt.hour, nextAt.minute),
      style: TextStyle(
        fontSize: 56,
        fontWeight: FontWeight.w400,
        height: 1.1,
        letterSpacing: -1.5,
        color: context.palette.morning,
      ),
    );
    final detail = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _relativeDay(nextAt, now),
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 4),
        Text(
          appStrings.nextAlarmIn(left),
          style: TextStyle(color: context.palette.muted, fontSize: 13),
        ),
      ],
    );
    return Material(
      color: context.palette.panel,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        key: const ValueKey('next-alarm'),
        onTap: controller.isAlarmBusy(alarm.id) ? null : () => _editTime(alarm),
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final expandedText =
                  MediaQuery.textScalerOf(context).scale(16) > 20;
              if (constraints.maxWidth < 300 || expandedText) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FittedBox(fit: BoxFit.scaleDown, child: time),
                    const SizedBox(height: 8),
                    detail,
                  ],
                );
              }
              return Row(
                children: [
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: time,
                    ),
                  ),
                  const SizedBox(width: 20),
                  Expanded(child: detail),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _emptyCard() => Padding(
    padding: const EdgeInsets.symmetric(vertical: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          controller.alarms.isEmpty
              ? appStrings.setYourFirstAlarm
              : appStrings.noUpcomingAlarm,
          style: const TextStyle(
            fontSize: 26,
            fontWeight: FontWeight.w600,
            height: 1.2,
            letterSpacing: -.6,
          ),
        ),
        if (controller.alarms.isEmpty) ...[
          const SizedBox(height: 12),
          Text(
            appStrings.firstAlarmHint,
            style: TextStyle(
              color: context.palette.muted,
              height: 1.5,
              fontSize: 14,
            ),
          ),
        ],
      ],
    ),
  );

  Widget _deviceCard() {
    final device = controller.device;
    final check = controller.deviceCheck;
    final missingPermission =
        !device.notifications ||
        !device.exactAlarms ||
        !device.fullScreenIntent;
    if (device.supported &&
        !missingPermission &&
        device.alarmVolume != 0 &&
        device.recoveryError == null &&
        device.error == null &&
        check?.heard == true &&
        check?.pending != true) {
      return const SizedBox.shrink();
    }
    final title = !device.supported && device.error != null
        ? appStrings.couldntCheckThisPhone
        : !device.supported
        ? appStrings.previewMode
        : missingPermission
        ? appStrings.checkPhonePermissions
        : device.alarmVolume == 0
        ? appStrings.alarmVolumeIsOff
        : device.recoveryError != null
        ? appStrings.restoreYourAlarmSchedule
        : device.error != null
        ? appStrings.couldntCheckThisPhone
        : check?.pending == true
        ? appStrings.alarmTestStarted
        : check?.heard == true
        ? appStrings.youConfirmedYouHeardTheAlarm
        : check?.heard == false
        ? appStrings.youReportedTheAlarmWasSilent
        : appStrings.thisPhoneHasntBeenTested;
    final text = !device.supported && device.error != null
        ? device.error!
        : !device.supported
        ? appStrings.previewCapabilities
        : missingPermission
        ? appStrings.permissionsBeforeNextAlarm
        : device.alarmVolume == 0
        ? appStrings.turnUpTheAlarmVolumeAndRun
        : device.recoveryError != null
        ? appStrings.retryRecoveryHint
        : device.error != null
        ? device.error!
        : check?.pending == true
        ? appStrings.reportTestResultHint
        : check?.heard == true
        ? appStrings.retestAfterSettingsChange
        : check?.heard == false
        ? appStrings.silentAlarmAdvice
        : appStrings.testTheAlarmWithYourScreenLocked;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: const ValueKey('home-device-check'),
        onTap: () => _checkDevice(),
        borderRadius: BorderRadius.circular(12),
        child: Semantics(
          button: true,
          label: device.supported
              ? appStrings.phoneCheck
              : appStrings.whatsAvailableHere,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(
                    !device.supported
                        ? Icons.visibility_outlined
                        : Icons.phonelink_ring_rounded,
                    color: context.palette.morning,
                    size: 22,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        text,
                        style: TextStyle(
                          color: context.palette.muted,
                          fontSize: 12,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(Icons.chevron_right_rounded, color: context.palette.muted),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _alarmCard(Alarm alarm) => Padding(
    key: ValueKey('alarm-card-${alarm.id}'),
    padding: const EdgeInsets.only(bottom: 10),
    child: Dismissible(
      key: ValueKey('swipe-alarm-${alarm.id}'),
      direction: controller.isAlarmBusy(alarm.id)
          ? DismissDirection.none
          : DismissDirection.endToStart,
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 24),
        decoration: BoxDecoration(
          color: const Color(0xFF572D2B),
          borderRadius: BorderRadius.circular(16),
        ),
        child: const Icon(Icons.delete_outline_rounded),
      ),
      confirmDismiss: (_) async {
        await _delete(alarm);
        return false;
      },
      child: Semantics(
        customSemanticsActions: {
          CustomSemanticsAction(label: appStrings.deleteAlarm): () =>
              _delete(alarm),
        },
        child: Material(
          color: context.palette.panel,
          borderRadius: BorderRadius.circular(16),
          child: InkWell(
            onTap: controller.isAlarmBusy(alarm.id) ? null : () => _edit(alarm),
            borderRadius: BorderRadius.circular(16),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (alarm.displayTitle.isNotEmpty)
                    Text(
                      alarm.displayTitle,
                      key: ValueKey('alarm-name-${alarm.id}'),
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  if (alarm.displayTitle.isNotEmpty) const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: InkWell(
                            key: ValueKey('alarm-time-${alarm.id}'),
                            onTap: controller.isAlarmBusy(alarm.id)
                                ? null
                                : () => _editTime(alarm),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              child: Text(
                                alarm.timeLabel,
                                style: TextStyle(
                                  fontSize: 36,
                                  fontWeight: FontWeight.w400,
                                  color: controller.isScheduled(alarm)
                                      ? context.palette.foreground
                                      : context.palette.muted,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      Semantics(
                        label: appStrings.toggleAlarmAt(
                          alarm.timeLabel,
                          controller.isScheduled(alarm)
                              ? appStrings.turnOff
                              : appStrings.turnOn,
                        ),
                        child: Switch(
                          key: ValueKey('alarm-toggle-${alarm.id}'),
                          value: controller.isScheduled(alarm),
                          onChanged:
                              controller.isAlarmBusy(alarm.id) ||
                                  !controller.device.supported
                              ? null
                              : (value) => _toggle(alarm, value),
                        ),
                      ),
                    ],
                  ),
                  Text(
                    alarm.repeatLabel,
                    style: TextStyle(
                      color: context.palette.muted,
                      fontSize: 13,
                    ),
                  ),
                  if (controller.scheduleError(alarm) case final message?) ...[
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        message,
                        style: TextStyle(color: context.palette.red),
                      ),
                    ),
                    if (controller.device.supported &&
                        controller.activeOccurrence(alarm.id) == null) ...[
                      Text(
                        context.strings.scheduleRecoveryNotice,
                        style: TextStyle(color: context.palette.muted),
                      ),
                      TextButton(
                        key: ValueKey('keep-off-${alarm.id}'),
                        onPressed: controller.isAlarmBusy(alarm.id)
                            ? null
                            : () => _toggle(alarm, false),
                        child: Text(context.strings.leaveOff),
                      ),
                    ],
                  ],
                  if (alarm.sound != 'system') ...[
                    const SizedBox(height: 4),
                    Row(
                      key: ValueKey('alarm-sound-${alarm.id}'),
                      children: [
                        Icon(
                          Icons.music_note_rounded,
                          size: 15,
                          color: context.palette.muted,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            alarm.displaySound,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            semanticsLabel: appStrings.selectedAlarmSound(
                              alarm.displaySound,
                            ),
                            style: TextStyle(
                              color: context.palette.muted,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 12,
                    runSpacing: 6,
                    children: [
                      Text(
                        alarm.requiresChallenge
                            ? '${alarm.challengeKind.label} · ${alarm.difficulty.label.toLowerCase()}'
                            : appStrings.standardAlarm,
                        style: TextStyle(
                          color: context.palette.muted,
                          fontSize: 12,
                        ),
                      ),
                      Text(
                        alarm.snoozeBudget == 0
                            ? appStrings.noSnoozes
                            : appStrings.minOfSnoozeTime(alarm.snoozeBudget),
                        style: TextStyle(
                          color: context.palette.morning,
                          fontSize: 12,
                        ),
                      ),
                      if (alarm.requiresChallenge &&
                          !alarm.fixedChallenge &&
                          alarm.escalateOnSnooze &&
                          alarm.snoozeBudget > 0)
                        Text(
                          appStrings.harderAfterEachSnooze,
                          style: TextStyle(
                            color: context.palette.morning,
                            fontSize: 12,
                          ),
                        ),
                      if (!controller.device.supported)
                        Text(
                          appStrings.draft,
                          style: TextStyle(
                            color: context.palette.muted,
                            fontSize: 12,
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _challenges() => ListView(
    padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
    children: [
      Text(appStrings.wakeUpYourMind, style: AppTypography.heading),
      const SizedBox(height: 8),
      Text(
        appStrings.practiceDescription,
        style: TextStyle(
          color: context.palette.muted,
          height: 1.4,
          fontSize: 14,
        ),
      ),
      const SizedBox(height: 16),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: ChallengeDifficulty.values
            .map(
              (level) => ChoiceChip(
                label: Text(level.label),
                selected: _practiceDifficulty == level,
                materialTapTargetSize: MaterialTapTargetSize.padded,
                onSelected: (_) => setState(() => _practiceDifficulty = level),
              ),
            )
            .toList(),
      ),
      const SizedBox(height: 12),
      const PhraseSettings(),
      const SizedBox(height: 12),
      ...ChallengeKind.values
          .where(
            (k) =>
                k != ChallengeKind.nfc ||
                controller.device.platform == 'android',
          )
          .map(
            (kind) => ListTile(
              key: ValueKey('practice-kind-${kind.name}'),
              contentPadding: EdgeInsets.zero,
              minVerticalPadding: 8,
              leading: Icon(
                challengeIcon(kind),
                color: context.palette.morning,
              ),
              title: Text(
                kind.label,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              subtitle: Text(
                kind.description,
                style: TextStyle(color: context.palette.muted, fontSize: 13),
              ),
              trailing: ExcludeSemantics(
                child: Icon(
                  Icons.play_arrow_rounded,
                  color: context.palette.morning,
                ),
              ),
              onTap: () => _practice(kind),
            ),
          ),
      Padding(
        padding: EdgeInsets.only(top: 16),
        child: Text(
          appStrings.difficultyAndEmergencyHint,
          style: TextStyle(
            color: context.palette.muted,
            fontSize: 12,
            height: 1.5,
          ),
        ),
      ),
    ],
  );
}

bool _sameDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

String _relativeDay(DateTime date, DateTime now) {
  if (_sameDay(date, now)) return appStrings.today;
  if (_sameDay(date, DateTime(now.year, now.month, now.day + 1))) {
    return appStrings.tomorrow;
  }
  final weekdays = [
    appStrings.monday,
    appStrings.tuesday,
    appStrings.wednesday,
    appStrings.thursday,
    appStrings.friday,
    appStrings.saturday,
    appStrings.sunday,
  ];
  return weekdays[date.weekday - 1];
}

String _dayTitle(DateTime date) => appFullDate(date);

class _SunMark extends StatelessWidget {
  const _SunMark({required this.size});
  final double size;
  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: context.palette.morning,
      borderRadius: BorderRadius.circular(size * .32),
    ),
    child: Icon(
      Icons.wb_twilight_rounded,
      color: context.palette.ink,
      size: size * .65,
    ),
  );
}

class _InfoCard extends StatelessWidget {
  const _InfoCard({
    required this.icon,
    required this.title,
    this.text = '',
    this.color,
    this.centered = false,
  });
  final IconData icon;
  final String title;
  final String text;
  final Color? color;
  final bool centered;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: (color ?? context.palette.morning).withValues(alpha: .06),
      borderRadius: BorderRadius.circular(16),
      border: Border.all(
        color: (color ?? context.palette.morning).withValues(alpha: .12),
      ),
    ),
    child: Row(
      crossAxisAlignment: centered
          ? CrossAxisAlignment.center
          : CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.only(top: centered ? 0 : 2),
          child: Icon(icon, color: color ?? context.palette.morning, size: 21),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: centered
                ? CrossAxisAlignment.center
                : CrossAxisAlignment.start,
            children: [
              Text(
                title,
                textAlign: centered ? TextAlign.center : TextAlign.start,
                style: TextStyle(
                  color: color ?? context.palette.morning,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (text.isNotEmpty) ...[
                const SizedBox(height: 5),
                Text(
                  text,
                  style: TextStyle(
                    color: context.palette.muted,
                    fontSize: 12,
                    height: 1.5,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (centered)
          const SizedBox(width: 33), // Balance the leading icon and spacing.
      ],
    ),
  );
}
