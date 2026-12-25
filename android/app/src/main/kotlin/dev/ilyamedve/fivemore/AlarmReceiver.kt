package dev.ilyamedve.fivemore

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class AlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_LOCALE_CHANGED) {
            AppLanguage.refreshNotifications(context)
            return
        }
        val engine = AlarmEngine(context)
        if (intent.action !in setOf(AlarmEngine.ACTION_FIRE, AlarmEngine.ACTION_SNOOZE, AlarmEngine.ACTION_DISMISS)) {
            runCatching { BedtimeReminder.restore(context) }
        }
        when (intent.action) {
            AlarmEngine.ACTION_FIRE -> {
                val id = intent.getStringExtra("alarmId") ?: return
                val occurrence = intent.getStringExtra("occurrenceId") ?: return
                val expectedAt = intent.getLongExtra("expectedAt", -1L)
                val delivery = AlarmRules.Registration(
                    occurrence = occurrence,
                    nextAt = intent.getLongExtra("storedAt", expectedAt),
                    triggerAt = expectedAt,
                    generation = if (intent.hasExtra("generation")) intent.getIntExtra("generation", -1) else null,
                )
                if (engine.fire(id, delivery)) {
                    engine.startPlayback()
                }
            }
            AlarmEngine.ACTION_DISMISS -> {
                val id = intent.getStringExtra("alarmId") ?: return
                val occurrence = intent.getStringExtra("occurrenceId") ?: return
                val alarm = engine.ringing() ?: return
                if (alarm.optString("id") != id || alarm.optString("dismissalMode", "challenge") != "normal") return
                runCatching { engine.dismiss(id, occurrenceId = occurrence, generation = intent.getIntExtra("generation", -1)) }
            }
            AlarmEngine.ACTION_SNOOZE -> {
                val id = intent.getStringExtra("alarmId") ?: return
                val occurrence = intent.getStringExtra("occurrenceId") ?: return
                runCatching { engine.snooze(id, occurrence, intent.getIntExtra("generation", -1)) }
            }
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_LOCKED_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            "android.app.action.SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED" -> engine.reschedule()
            Intent.ACTION_TIME_CHANGED,
            Intent.ACTION_TIMEZONE_CHANGED -> engine.reschedule(clockChanged = true)
        }
    }
}
