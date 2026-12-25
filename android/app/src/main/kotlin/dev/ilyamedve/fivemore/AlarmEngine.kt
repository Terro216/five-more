package dev.ilyamedve.fivemore

import android.app.AlarmManager
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.nfc.NfcManager
import android.media.AudioManager
import android.os.Build
import android.os.PowerManager
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID
import android.os.SystemClock
import android.provider.Settings

/** The native engine, not Flutter, owns every active occurrence and its snooze budget. */
class AlarmEngine(private val context: Context) {
    private val store = AlarmStore(context)
    private val manager = context.getSystemService(AlarmManager::class.java)
    private data class TestMetadata(val sourceId: String, val startedAt: Long, val dueAt: Long)

    fun status(): Map<String, Any?> {
        val retrying = AlarmStore.hasPendingWrite
        runCatching { store.retryPending() }
        if (retrying && !AlarmStore.hasPendingWrite && safetyError == "alarm_history_pending") safetyError = null
        val alarms = store.alarms()
        val exact = canSchedule()
        val now = System.currentTimeMillis()
        val configs = alarms.map { it.toMap() + ("scheduled" to (exact && confirmed(it, now))) }
        val result = mutableMapOf<String, Any?>(
            "platform" to "android",
            "supported" to true,
            "exactAlarms" to exact,
            "notifications" to notificationsEnabled(),
            "fullScreenIntent" to fullScreenAvailable(),
            "batteryOptimized" to !context.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(context.packageName),
            "alarmVolume" to context.getSystemService(AudioManager::class.java).getStreamVolume(AudioManager.STREAM_ALARM),
            "alarmMaxVolume" to context.getSystemService(AudioManager::class.java).getStreamMaxVolume(AudioManager.STREAM_ALARM),
            "deviceAdminActive" to AlarmDeviceAdminReceiver.active(context),
            "powerMenuGuardActive" to PowerMenuProtection.active(context),
            "bootRecoverySupported" to true,
            "recoveryError" to (recoveryFailure ?: store.recoveryError),
            "scheduledCount" to configs.count { it["scheduled"] == true },
            "alarms" to configs,
            "error" to (safetyError ?: if (AlarmStore.hasPendingWrite) "alarm_history_pending" else null),
        )
        alarms.firstNotNullOfOrNull { alarm ->
            val id = alarm.optString("id")
            val source = alarm.optString("testSourceId")
            val started = alarm.optLong("testStartedAt")
            val due = alarm.optLong("testDueAt")
            if (!AlarmRules.isPreviewId(id) || !alarm.optBoolean("enabled") ||
                alarm.optString("state") !in listOf("scheduled", "ringing", "snoozed") ||
                source.isBlank() || source.startsWith("preview:") || started <= 0 || due < started) null
            else mapOf("sourceAlarmId" to source, "previewAlarmId" to id, "startedAt" to started, "dueAt" to due)
        }?.let { result["activeTest"] = it }
        UpcomingAlarmNotification.refresh(context)
        return result
    }

    private fun confirmed(alarm: JSONObject, now: Long): Boolean {
        if (!alarm.optBoolean("enabled")) return false
        if (alarm.optString("state") == "ringing") return true
        return (registeredTrigger(alarm) ?: 0L) > now
    }

    private fun registeredTrigger(alarm: JSONObject): Long? =
        registrations[alarm.getString("id")]?.takeIf {
            it.generation == alarm.optInt("snoozesUsed") &&
                it.matches(alarm.optString("occurrenceId"), alarm.optLong("nextAt"))
        }?.triggerAt

    fun canSchedule(): Boolean = Build.VERSION.SDK_INT < 31 || manager.canScheduleExactAlarms()

    fun notificationsEnabled(): Boolean {
        val notifications = context.getSystemService(NotificationManager::class.java)
        val channel = notifications.getNotificationChannel(AlarmRingingService.CHANNEL_ID)
        return notifications.areNotificationsEnabled() && (channel == null || channel.importance != NotificationManager.IMPORTANCE_NONE)
    }

    fun fullScreenAvailable(): Boolean {
        val notifications = context.getSystemService(NotificationManager::class.java)
        val channel = notifications.getNotificationChannel(AlarmRingingService.CHANNEL_ID)
        return (Build.VERSION.SDK_INT < 34 || notifications.canUseFullScreenIntent()) &&
            (channel == null || channel.importance >= NotificationManager.IMPORTANCE_HIGH)
    }

    fun schedule(arguments: Map<*, *>): Map<String, Any?> = scheduleInternal(arguments)

    private fun scheduleInternal(arguments: Map<*, *>, test: TestMetadata? = null): Map<String, Any?> {
        val id = arguments["id"] as? String ?: return fail("invalid_id")
        if (id.isBlank() || id.length > 128) return fail("invalid_id")
        if (test != null && (!AlarmRules.isPreviewId(id) || test.dueAt <= System.currentTimeMillis())) return fail("invalid_test_delay")
        val old = store.get(id)
        if (old != null && old.optString("state") in listOf("ringing", "snoozed")) return fail("alarm_active")
        val hour = (arguments["hour"] as? Number)?.toInt() ?: return fail("invalid_hour")
        val minute = (arguments["minute"] as? Number)?.toInt() ?: return fail("invalid_minute")
        val snoozeMinutes = (arguments["snoozeMinutes"] as? Number)?.toInt() ?: 5
        val maxSnoozes = (arguments["maxSnoozes"] as? Number)?.toInt() ?: 3
        val budget = (arguments["snoozeBudgetMinutes"] as? Number)?.toInt() ?: maxSnoozes * snoozeMinutes
        val ramp = (arguments["volumeRampSeconds"] as? Number)?.toInt() ?: 10
        if (budget !in 0..300 || ramp !in 0..60) return fail("invalid_schedule")
        val weekdays = (arguments["weekdays"] as? List<*>)?.mapNotNull { (it as? Number)?.toInt() } ?: emptyList()
        if (hour !in 0..23 || minute !in 0..59 || snoozeMinutes !in 1..30 || maxSnoozes !in 0..10 || weekdays.any { it !in 1..7 }) return fail("invalid_schedule")
        val mode = arguments["dismissalMode"] ?: "challenge"
        if (mode !in setOf("normal", "challenge")) return fail("invalid_schedule")
        if (arguments.containsKey("vibration") && arguments["vibration"] !is Boolean) return fail("invalid_schedule")
        if (arguments.containsKey("deleteAfterDismiss") && arguments["deleteAfterDismiss"] !is Boolean) return fail("invalid_schedule")
        val challenge = AlarmRules.challengeOptions(arguments, fromStoredConfiguration = test != null)
            ?: return fail("invalid_challenge")
        val enabled = arguments["enabled"] as? Boolean ?: true
        val oneShotAt = (arguments["oneShotAt"] as? Number)?.toLong() ?: 0L
        if (test == null && enabled && oneShotAt != 0L && (oneShotAt <= System.currentTimeMillis() || weekdays.isNotEmpty())) return fail("invalid_schedule")
        val order = (arguments["mixOrder"] as? List<*>)?.filterIsInstance<String>() ?: emptyList()
        if (order.size > 12 || order.any { it !in setOf("math", "memory", "stroop", "sequence", "mirror", "captcha", "qr", "nfc", "shake", "maze", "flags") }) return fail("invalid_challenge")
        val qr = (arguments["qrValue"] as? String ?: "").take(2048)
        if (mode == "challenge" && (challenge.kind == "qr" || (challenge.kind == "mixed" && "qr" in order)) && qr.isBlank()) return fail("invalid_challenge")
        val nfcDigest = (arguments["nfcDigest"] as? String).orEmpty()
        if (nfcDigest.isNotEmpty() && !AlarmRules.validNfcDigest(nfcDigest)) return fail("invalid_challenge")
        if (mode == "challenge" && (challenge.kind == "nfc" || (challenge.kind == "mixed" && "nfc" in order))) {
            if (nfcDigest.isEmpty()) return fail("invalid_challenge")
            if (enabled) {
                val adapter = context.getSystemService(NfcManager::class.java)?.defaultAdapter ?: return fail("nfc_unsupported")
                if (!adapter.isEnabled) return fail("nfc_disabled")
            }
        }
        val sound = arguments["sound"] as? String ?: "system"
        if (enabled) try { ExtrasBridge.soundUri(context, sound) } catch (_: Exception) { return fail("sound_unavailable", context.appText(R.string.this_alarm_sound_is_unavailable_choose_it_again)) }
        if (enabled && !canSchedule()) return fail("exact_alarm_permission")
        val alarm = JSONObject()
            .put("id", id).put("title", (arguments["title"] as? String ?: "").take(160))
            .put("dismissalMode", mode).put("vibration", arguments["vibration"] as? Boolean ?: true)
            .put("deleteAfterDismiss", test == null && weekdays.isEmpty() && arguments["deleteAfterDismiss"] == true)
            .put("configurationId", arguments["configurationId"] as? String ?: "")
            .put("hour", hour).put("minute", minute).put("weekdays", JSONArray(weekdays.distinct()))
            .put("enabled", enabled).put("snoozeMinutes", snoozeMinutes).put("maxSnoozes", maxSnoozes)
            .put("snoozeBudgetMinutes", budget).put("snoozedMinutes", 0).put("volumeRampSeconds", ramp)
            .put("armedAt", (arguments["armedAt"] as? Number)?.toLong() ?: 0L)
            .put("challengeKind", challenge.kind).put("difficulty", challenge.difficulty)
            .put("escalateOnSnooze", challenge.escalateOnSnooze)
            .put("moveSnoozeButton", challenge.moveSnoozeButton)
            .put("oneShotAt", if (test == null) oneShotAt else 0L)
            .put("mixOrder", JSONArray(order)).put("qrValue", qr).put("nfcDigest", nfcDigest)
            .put("sound", sound).put("soundLabel", (arguments["soundLabel"] as? String ?: context.appText(R.string.system_alarm_sound)).take(80))
            .put("background", (arguments["background"] as? String ?: "").takeIf(BackgroundRules::validName) ?: "")
            .put("backgroundFrame", JSONObject(BackgroundRules.frame(arguments["backgroundFrame"])))
            .put("snoozesUsed", 0).put("occurrenceId", UUID.randomUUID().toString())
            .put("state", if (enabled) "scheduled" else "disabled")
        val nextAt = if (enabled) {
            test?.dueAt ?: if (oneShotAt > 0) oneShotAt else nextOccurrence(alarm)
        } else 0L
        alarm.put("nextAt", nextAt)
        if (test != null) {
            alarm.put("testSourceId", test.sourceId)
                .put("testStartedAt", test.startedAt)
                .put("testDueAt", test.dueAt)
        }
        store.put(alarm)
        try {
            if (enabled) arm(alarm) else cancelPending(id)
        } catch (error: Exception) {
            if (old == null) {
                store.remove(id)
                cancelPending(id)
            } else {
                store.put(old)
                // FLAG_UPDATE_CURRENT may already have replaced the pending intent's extras.
                if (old.optBoolean("enabled")) tryArm(old)
            }
            UpcomingAlarmNotification.refresh(context)
            return fail("schedule_failed", error.message)
        }
        silencedAlarmIds.remove(id)
        UpcomingAlarmNotification.refresh(context)
        return success(alarm)
    }

    /** Disable a schedule. An already ringing alarm must be resolved through the wake-up screen. */
    fun cancel(id: String, remove: Boolean = false): Map<String, Any?> {
        val alarm = store.get(id) ?: return mapOf("ok" to true)
        if (alarm.optString("state") in listOf("ringing", "snoozed")) return fail("alarm_active")
        alarm.put("enabled", false).put("state", "disabled").put("nextAt", 0L)
        if (remove) store.remove(id) else store.put(alarm)
        cancelPending(id)
        UpcomingAlarmNotification.refresh(context)
        return success(alarm)
    }

    fun snooze(id: String, occurrence: String, generation: Int, minutes: Int? = null): Map<String, Any?> {
        val alarm = ringing() ?: return fail("not_ringing")
        if (alarm.optString("id") != id || alarm.optString("occurrenceId") != occurrence ||
            alarm.optInt("snoozesUsed") != generation) return fail("not_ringing")
        val budget = alarm.optInt("snoozeBudgetMinutes", alarm.optInt("maxSnoozes", 3) * alarm.optInt("snoozeMinutes", 5))
        val spent = alarm.optInt("snoozedMinutes", alarm.optInt("snoozesUsed") * alarm.optInt("snoozeMinutes", 5))
        val chosen = minutes ?: minOf(alarm.optInt("snoozeMinutes", 5), budget - spent)
        val snooze = AlarmRules.nextBudgetSnooze(System.currentTimeMillis(), alarm.optInt("snoozesUsed"), spent, chosen, budget)
            ?: return fail("snooze_limit")
        if (!canSchedule()) return fail("exact_alarm_permission")
        alarm.put("snoozesUsed", snooze.used).put("snoozedMinutes", snooze.totalMinutes)
            .put("state", "snoozed")
            .put("nextAt", snooze.nextAt)
        // No state or budget change until both scheduling and persistence
        // succeed. A stale broadcast is fenced by expectedAt and state.
        try {
            arm(alarm)
            store.snooze(alarm)
        } catch (error: Exception) {
            runCatching { cancelPending(id) }
            return fail("schedule_failed", error.message)
        }
        refreshService()
        return success(alarm)
    }

    fun dismiss(id: String, emergency: Boolean = false, timedOut: Boolean = false, occurrenceId: String? = null, generation: Int? = null): Map<String, Any?> {
        if (timedOut && !AlarmRules.isPreviewId(id)) return fail("invalid_test_id")
        if (emergency || timedOut) {
            return AlarmSafety.resolveOrSilence(
                operation = { dismissPersisted(id, emergency, timedOut, occurrenceId, generation) },
                silenceWithoutPersistence = { silenceAfterPersistenceFailure(id) },
                failure = { fail("emergency_state_not_saved", it.message) },
            )
        }
        return dismissPersisted(id, emergency = false, timedOut = false, occurrenceId, generation)
    }

    private fun dismissPersisted(id: String, emergency: Boolean, timedOut: Boolean, occurrenceId: String? = null, generation: Int? = null): Map<String, Any?> {
        val alarm = store.get(id) ?: return fail("not_found")
        if (occurrenceId != null && (alarm.optString("occurrenceId") != occurrenceId || alarm.optInt("snoozesUsed") != generation)) return fail("not_ringing")
        if (alarm.optString("state") !in listOf("ringing", "snoozed")) return fail("not_ringing")
        val type = if (timedOut) "timed_out" else if (emergency) "emergency_dismissed" else "dismissed"
        resolve(alarm, type)
        refreshService()
        return success(alarm)
    }

    private fun silenceAfterPersistenceFailure(id: String) {
        // Process-local only: we cannot claim a saved dismissal when storage failed.
        // Suppression prevents the UI's resume/poll path restarting this same sound.
        silencedAlarmIds.add(id)
        safetyError = "emergency_state_not_saved"
        // Cancelling a queued preview or a snoozed alarm must never stop
        // another real alarm's player, even if persistence has failed.
        if (AlarmRingingService.playbackAlarmId == id) stopPlayback()
        // A different queued alarm can continue if its state remains readable.
        try { refreshService() } catch (_: Exception) { }
    }

    /** Receivers verify occurrence and due time so stale broadcasts cannot reset a budget. */
    fun fire(id: String, delivery: AlarmRules.Registration): Boolean {
        val alarm = store.get(id) ?: return false
        if (!alarm.optBoolean("enabled") || id in silencedAlarmIds) return false
        val now = System.currentTimeMillis()
        if (!delivery.acceptsFire(
                alarm.optString("occurrenceId"), alarm.optLong("nextAt"), alarm.optInt("snoozesUsed"),
                alarm.optString("state"), AlarmRules.isPreviewId(id), now, registrations[id],
            )) return false
        registrations.remove(id)
        // A re-delivered real ring only needs its service back. Rewriting
        // the record here could lose queue position or duplicate history.
        if (alarm.optString("state") == "ringing" && !AlarmRules.isPreviewId(id)) return true
        if (alarm.optLong("firedAt") == 0L) alarm.put("firedAt", now)
        if (!alarm.has("quietGeneration") || alarm.optInt("quietGeneration") != alarm.optInt("snoozesUsed")) {
            alarm.put("quietGeneration", alarm.optInt("snoozesUsed"))
                .put("quietUsed", 0).put("quietDeadline", 0L).put("quietBoot", -1)
                .put("ringStartedElapsed", SystemClock.elapsedRealtime()).put("ringBoot", bootCount())
        }
        val firstDelivery = alarm.optString("state") != "ringing"
        val ringingSince = AlarmRules.ringingSinceAfterFire(alarm.optString("state"), alarm.optLong("ringingSince"), now)
        val lastOrder = ringingQueue().maxOfOrNull { it.ringOrder() } ?: 0L
        val order = AlarmRules.ringOrder(alarm.optString("state"), alarm.ringOrder(), lastOrder, now)
        alarm.put("state", "ringing").put("ringingSince", ringingSince).put("ringOrder", order).put("nextAt", 0L)
        try {
            store.fire(alarm, now, firstDelivery)
        } catch (_: Exception) {
            // The store retained the verified ring in memory for playback.
            safetyError = "alarm_history_pending"
        }
        UpcomingAlarmNotification.refresh(context)
        return true
    }

    private fun JSONObject.ringOrder() = optLong("ringOrder", optLong("ringingSince"))

    private fun ringingQueue() = store.alarms()
        .filter { it.optString("state") == "ringing" && it.optString("id") !in silencedAlarmIds }
        .sortedBy { AlarmRules.RingPosition(it.getString("id"), it.ringOrder()) }

    fun ringing(): JSONObject? = ringingQueue().firstOrNull()

    fun bootCount(): Int = runCatching {
        Settings.Global.getInt(context.contentResolver, Settings.Global.BOOT_COUNT, -1)
    }.getOrDefault(-1)

    fun quietRemaining(alarm: JSONObject): Long = AlarmAudioRules.remaining(
        SystemClock.elapsedRealtime(), alarm.optLong("quietDeadline"), alarm.optInt("quietBoot", -1), bootCount())

    fun quiet(id: String, occurrence: String, generation: Int): Map<String, Any?> {
        val alarm = store.get(id) ?: return fail("not_found")
        if (alarm.optString("state") != "ringing" || alarm.optString("occurrenceId") != occurrence ||
            alarm.optInt("snoozesUsed") != generation) return fail("not_ringing")
        if (!AlarmAudioRules.canQuiet(alarm.optInt("quietUsed"), quietRemaining(alarm))) return fail("quiet_unavailable")
        val boot = bootCount()
        if (boot < 0) return fail("quiet_unavailable")
        alarm.put("quietUsed", alarm.optInt("quietUsed") + 1)
            .put("quietDeadline", SystemClock.elapsedRealtime() + AlarmAudioRules.QUIET_MS)
            .put("quietBoot", boot).put("quietGeneration", generation)
        store.put(alarm)
        return success(alarm)
    }

    fun getRingingAlarm(): Map<String, Any?>? {
        val queue = ringingQueue()
        val current = queue.firstOrNull() ?: return null
        return current.toMap() + mapOf(
            "quietRemainingSeconds" to ((quietRemaining(current) + 999) / 1000),
            "waitingAlarms" to queue.drop(1).count { !AlarmRules.isPreviewId(it.getString("id")) },
        )
    }

    fun getSnoozedAlarms(): List<Map<String, Any?>> = store.alarms()
        .filter { it.optString("state") == "snoozed" && it.optBoolean("enabled") }
        .map { it.toMap() + ("nextAt" to (registeredTrigger(it) ?: it.optLong("nextAt"))) }
        .sortedBy { it["nextAt"] as Long }

    /** A separate native occurrence exercises delivery without changing the user's schedule. */
    fun testAlarm(id: String, delayValue: Any? = null): Map<String, Any?> {
        val delaySeconds = AlarmRules.testDelaySeconds(delayValue) ?: return fail("invalid_test_delay")
        if (AlarmRules.isPreviewId(id)) return fail("invalid_id")
        val alarm = store.get(id) ?: return fail("not_found")
        if (alarm.optString("state") in listOf("ringing", "snoozed")) return fail("alarm_active")
        if (store.alarms().any {
            AlarmRules.isPreviewId(it.optString("id")) && it.optBoolean("enabled") &&
                it.optString("state") in listOf("scheduled", "ringing", "snoozed")
        }) return fail("test_alarm_active")
        // A dedicated occurrence preserves the user's real schedule.
        val testId = "preview:${UUID.randomUUID()}"
        val args = alarm.toMap().toMutableMap()
        args["id"] = testId
        args["enabled"] = true
        args["title"] = context.appText(R.string.test_alarm)
        args["weekdays"] = emptyList<Int>()
        val startedAt = System.currentTimeMillis()
        return scheduleInternal(args, TestMetadata(id, startedAt, startedAt + delaySeconds * 1_000L))
    }

    /** Idempotent preview cleanup. A ringing test uses the same emergency-silence safety path. */
    fun cancelTestAlarm(id: String): Map<String, Any?> {
        if (!AlarmRules.isPreviewId(id)) return fail("invalid_test_id")
        return AlarmSafety.resolveOrSilence(
            operation = {
                val alarm = store.get(id) ?: return@resolveOrSilence mapOf("ok" to true)
                cancelPending(id)
                if (alarm.optString("state") == "ringing") {
                    dismissPersisted(id, emergency = true, timedOut = false)
                }
                store.remove(id)
                silencedAlarmIds.remove(id)
                refreshService()
                mapOf("ok" to true)
            },
            silenceWithoutPersistence = { silenceAfterPersistenceFailure(id) },
            failure = { fail("emergency_state_not_saved", it.message) },
        )
    }

    /** Explicit foreground retry also reconciles audio after resolving an expired saved ring. */
    fun restoreAlarms(): Map<String, Any?> {
        reschedule(skipRinging = true)
        refreshService()
        val failure = recoveryFailure ?: store.recoveryError
        return if (failure == null) mapOf("ok" to true) else fail(failure)
    }

    /** Boot/time changes only schedule AlarmManager work; never start media playback from boot. */
    fun reschedule(clockChanged: Boolean = false, skipRinging: Boolean = false, resume: Boolean = false) {
        val now = System.currentTimeMillis()
        var failure: String? = null
        try {
            val alarms = store.alarms().filter { it.optBoolean("enabled") }
            if (alarms.isNotEmpty() && !canSchedule()) {
                registrations.clear()
                failure = "exact_alarm_permission"
            } else alarms.forEach { alarm ->
                // Reconcile on cold start and after permission changes. A
                // warm foreground transition does not rewrite every record.
                if (resume && alarm.optString("state") != "ringing" && confirmed(alarm, now)) return@forEach
                try {
                    val plan = AlarmRules.recoveryPlan(
                        enabled = true,
                        state = alarm.optString("state"),
                        nextAt = alarm.optLong("nextAt"),
                        ringingSince = alarm.optLong("ringingSince", now),
                        now = now,
                        clockChanged = clockChanged,
                        preview = AlarmRules.isPreviewId(alarm.optString("id")),
                        oneShot = alarm.optLong("oneShotAt") > 0L,
                        skipRinging = skipRinging,
                    )
                    when (plan.action) {
                        AlarmRules.RecoveryAction.IGNORE -> Unit
                        AlarmRules.RecoveryAction.REARM, AlarmRules.RecoveryAction.NEXT_OCCURRENCE -> {
                            // Never mint another occurrence or reset snoozes during recovery.
                            val next = if (plan.action == AlarmRules.RecoveryAction.NEXT_OCCURRENCE)
                                nextOccurrence(alarm, now) else plan.nextAt
                            rearm(alarm, next)
                        }
                        AlarmRules.RecoveryAction.RESOLVE -> {
                            resolve(alarm, checkNotNull(plan.event))?.let { failure = it }
                        }
                    }
                } catch (_: SecurityException) {
                    registrations.remove(alarm.getString("id"))
                    // Access can change between canSchedule and setAlarmClock.
                    failure = "exact_alarm_permission"
                } catch (_: Exception) {
                    registrations.remove(alarm.getString("id"))
                    // Keep saved state for a later retry and expose restoration failure.
                    failure = "schedule_failed"
                }
            }
            // TIME_SET may resolve the last playing occurrence while no Activity is open.
            // A preview's old timeout would otherwise see not_ringing and leave audio running.
            // A fresh successful store read is required; read failure leaves existing audio alone.
            AlarmSafety.stopRecoveredPlaybackIfIdle(
                hasRingingAlarm = { ringing() != null },
                stopPlayback = ::stopPlayback,
            )
        } catch (_: Exception) {
            failure = "schedule_failed"
        }
        recoveryFailure = failure
        try { if (store.recoveryError != failure) store.recoveryError = failure }
        catch (_: Exception) { recoveryFailure = "schedule_failed" }
        UpcomingAlarmNotification.refresh(context)
    }

    private fun recordEvent(alarm: JSONObject, type: String) {
        try { store.event(alarm, type) }
        catch (_: Exception) { safetyError = "alarm_history_pending" }
    }

    private fun rearm(alarm: JSONObject, triggerAt: Long) {
        AlarmRules.rearm(
            state = alarm.optString("state"),
            preview = AlarmRules.isPreviewId(alarm.getString("id")),
            storedAt = alarm.getLong("nextAt"),
            triggerAt = triggerAt,
            persistDeadline = { store.put(alarm.put("nextAt", it)) },
            register = { arm(alarm, it) },
        )
    }

    private fun tryArm(alarm: JSONObject, triggerAt: Long = alarm.getLong("nextAt")): String? {
        val failure = try {
            if (!canSchedule()) "exact_alarm_permission"
            else {
                rearm(alarm, triggerAt)
                return null
            }
        } catch (_: SecurityException) { "exact_alarm_permission" }
        catch (_: Exception) { "schedule_failed" }
        registrations.remove(alarm.getString("id"))
        recoveryFailure = failure
        runCatching { store.recoveryError = failure }
        recordEvent(alarm, "schedule_failed")
        return failure
    }

    private fun resolve(alarm: JSONObject, type: String): String? {
        val previous = JSONObject(alarm.toString())
        val repeats = alarm.optJSONArray("weekdays")?.length() ?: 0
        if (repeats == 0) {
            alarm.put("enabled", false).put("state", "disabled").put("nextAt", 0L)
        } else {
            alarm.put("occurrenceId", UUID.randomUUID().toString())
                .put("state", "scheduled").put("snoozesUsed", 0).put("snoozedMinutes", 0).put("quietGeneration", -1)
                .put("firedAt", 0L).put("ringingSince", 0L)
                .put("nextAt", nextOccurrence(alarm))
        }
        store.finish(previous, alarm, type)
        val id = alarm.getString("id")
        silencedAlarmIds.remove(id)
        if (alarm.optBoolean("enabled")) return tryArm(alarm)
        runCatching { cancelPending(id) }
        return null
    }

    private fun arm(alarm: JSONObject, triggerAt: Long = alarm.getLong("nextAt")) {
        val id = alarm.getString("id")
        val show = PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java)
            .setData(Uri.parse("fivemore://show/${Uri.encode(id)}"))
            .putExtra("alarmId", id).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val registration = AlarmRules.Registration(
            alarm.getString("occurrenceId"), alarm.getLong("nextAt"), triggerAt, alarm.optInt("snoozesUsed"),
        )
        registrations.remove(id)
        manager.setAlarmClock(AlarmManager.AlarmClockInfo(triggerAt, show), pending(id, registration))
        registrations[id] = registration
    }

    private fun pending(id: String, registration: AlarmRules.Registration): PendingIntent = PendingIntent.getBroadcast(context, 0,
        Intent(context, AlarmReceiver::class.java).setAction(ACTION_FIRE)
            .setData(Uri.parse("fivemore://fire/${Uri.encode(id)}"))
            .putExtra("alarmId", id)
            .putExtra("occurrenceId", registration.occurrence)
            .putExtra("generation", checkNotNull(registration.generation))
            .putExtra("storedAt", registration.nextAt)
            .putExtra("expectedAt", registration.triggerAt),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)

    private fun cancelPending(id: String) {
        registrations.remove(id)
        val intent = Intent(context, AlarmReceiver::class.java).setAction(ACTION_FIRE)
            .setData(Uri.parse("fivemore://fire/${Uri.encode(id)}"))
        val pending = PendingIntent.getBroadcast(context, 0, intent, PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE)
        if (pending != null) {
            manager.cancel(pending)
            pending.cancel()
        }
    }

    private fun stopPlayback() {
        context.stopService(Intent(context, AlarmRingingService::class.java))
        // A killed service may never receive onDestroy after a snooze or dismissal.
        AlarmVolumeGuard(context).restore()
    }

    private fun refreshService() {
        UpcomingAlarmNotification.refresh(context)
        if (ringing() == null) {
            stopPlayback()
        } else {
            startPlayback()
        }
    }

    /** Called only by an exact-alarm receiver or an explicit foreground action. */
    fun startPlayback() {
        try {
            context.startForegroundService(Intent(context, AlarmRingingService::class.java))
        } catch (_: Exception) {
            retryPlayback()
        }
    }

    fun retryPlayback() {
        safetyError = "alarm_audio_error"
        runCatching {
            val current = ringing() ?: return
            val now = System.currentTimeMillis()
            val id = current.getString("id")
            val elapsed = now - current.optLong("ringingSince")
            if (AlarmRules.isPreviewId(id) && elapsed >= AlarmRules.PREVIEW_RING_LIMIT_MS) {
                dismiss(id, timedOut = true, occurrenceId = current.getString("occurrenceId"),
                    generation = current.optInt("snoozesUsed"))
                return
            }
            val backoff = if (elapsed < 30_000L) 5_000L else 60_000L
            val deadline = now + minOf(backoff, AlarmRules.automaticStopDelay(id, current.optLong("ringingSince"), now) ?: backoff)
            // Retry the same occurrence. Its snooze budget, ramp and preview
            // deadline are never renewed by a service launch failure.
            tryArm(current, deadline)
        }
    }

    private fun success(alarm: JSONObject) = mapOf("ok" to true, "nextAt" to alarm.optLong("nextAt"), "snoozesUsed" to alarm.optInt("snoozesUsed"), "alarm" to alarm.toMap())

    companion object {
        const val ACTION_FIRE = "dev.ilyamedve.fivemore.FIRE"
        const val ACTION_DISMISS = "dev.ilyamedve.fivemore.DISMISS"
        const val ACTION_SNOOZE = "dev.ilyamedve.fivemore.SNOOZE"
        // Android exposes no per-application list of clock registrations.
        // Confirm only a successful setAlarmClock for this exact occurrence.
        private val registrations = mutableMapOf<String, AlarmRules.Registration>()
        private val silencedAlarmIds = mutableSetOf<String>()
        private var safetyError: String? = null
        fun reportAudioFailure() { safetyError = "alarm_audio_error" }
        fun reportPlayerStarted() {
            if (safetyError == "alarm_audio_error") safetyError = null
        }
        private var recoveryFailure: String? = null

        fun fail(error: String, message: String? = null): Map<String, Any?> = mapOf("ok" to false, "error" to error, "message" to message)

        fun nextOccurrence(alarm: JSONObject, now: Long = System.currentTimeMillis()): Long {
            val days = alarm.optJSONArray("weekdays") ?: JSONArray()
            val weekdays = (0 until days.length()).map { days.getInt(it) }.toSet()
            return AlarmRules.nextOccurrence(alarm.getInt("hour"), alarm.getInt("minute"), weekdays, now)
        }
    }
}
