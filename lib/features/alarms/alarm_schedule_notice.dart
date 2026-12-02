import 'package:flutter/material.dart';

import '../../l10n/strings.dart';
import '../../services/alarm_gateway.dart';

String alarmCountdown(DateTime at, DateTime now) {
  final total =
      (at.difference(now).inMilliseconds / Duration.millisecondsPerMinute)
          .ceil()
          .clamp(0, 10000000);
  final hours = total ~/ 60;
  final minutes = total % 60;
  return hours > 0
      ? appStrings.hoursMinutes(hours, minutes.toString().padLeft(2, '0'))
      : appStrings.minutesShort(minutes);
}

void showScheduledAlarmNotice(
  BuildContext context,
  AlarmResult result,
  DateTime now,
) {
  final alarm = result.alarm;
  final at = result.nextAt?.toLocal();
  if (!result.ok ||
      alarm == null ||
      !alarm.enabled ||
      alarm.id.startsWith('preview:') ||
      at == null ||
      !at.isAfter(now)) {
    return;
  }
  final message = context.strings.alarmScheduledIn(
    appClock(at.hour, at.minute),
    alarmCountdown(at, now),
  );
  ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 3),
        content: Text(message),
      ),
    );
}
