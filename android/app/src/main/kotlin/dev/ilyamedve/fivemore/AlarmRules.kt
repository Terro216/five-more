package dev.ilyamedve.fivemore

import java.util.Calendar
import java.util.TimeZone

/** Pure scheduling rules shared by the receiver/service and covered without an Android runtime. */
object AlarmRules {
    data class Snooze(val used: Int, val nextAt: Long, val totalMinutes: Int = 0)
    data class ChallengeOptions(
        val kind: String,
        val difficulty: String,
        val escalateOnSnooze: Boolean,
        val moveSnoozeButton: Boolean,
    )
    enum class RecoveryAction { IGNORE, REARM, NEXT_OCCURRENCE, RESOLVE }
    data class RecoveryPlan(val action: RecoveryAction, val nextAt: Long = 0L, val event: String? = null)

    const val PREVIEW_RING_LIMIT_MS = 15 * 60_000L
    const val MISSED_ALARM_GRACE_MS = 15 * 60_000L

    /** Keep the original start for statistics and for the bounded preview. */
    fun ringingSinceAfterFire(previousState: String, previousSince: Long, now: Long): Long =
        if (previousState == "ringing" && previousSince > 0L) previousSince else now

    // Ordering and elapsed ring time are independent. Wall clock corrections
    // and rewriting a record (e.g. quiet mode) must not rotate a live queue.
    fun ringOrder(previousState: String, previousOrder: Long, lastOrder: Long, now: Long): Long =
        if (previousState == "ringing" && previousOrder > 0L) previousOrder
        else maxOf(now, lastOrder + 1)

    data class RingPosition(val id: String, val order: Long) : Comparable<RingPosition> {
        override fun compareTo(other: RingPosition): Int =
            compareValuesBy(this, other, { isPreviewId(it.id) }, { it.order }, { it.id })
    }

    // nextAt is the persisted deadline, including zero for an active ring.
    // A boot/retry can arrange playback later without changing that record.
    data class Registration(
        val occurrence: String,
        val nextAt: Long,
        val triggerAt: Long = nextAt,
        val generation: Int? = null,
    ) {
        fun matches(current: String, deadline: Long): Boolean =
            current.isNotBlank() && occurrence == current && nextAt > 0L && nextAt == deadline

        fun acceptsFire(
            currentOccurrence: String, currentDeadline: Long, currentGeneration: Int,
            state: String, preview: Boolean, now: Long, latest: Registration?,
        ): Boolean {
            if (occurrence.isBlank() || occurrence != currentOccurrence || nextAt != currentDeadline) return false
            if (triggerAt <= 0L || now + 1_000L < triggerAt) return false
            if (state !in listOf("scheduled", "ringing", "snoozed")) return false
            if (latest != null && latest != this) return false
            // Legacy intents have only the original deadline. They cannot
            // authorize a separate playback trigger.
            if (generation == null) return triggerAt == nextAt
            if (generation != currentGeneration) return false
            if (triggerAt == nextAt) return true
            return !preview && (state == "ringing" ||
                (state == "snoozed" && nextAt > 0L && nextAt <= triggerAt))
        }
    }

    /** A verified wake-up already has a durable identity and budget. Do not
     * depend on another write to resume it, even with no free storage. */
    fun rearm(
        state: String, preview: Boolean, storedAt: Long, triggerAt: Long,
        persistDeadline: (Long) -> Unit, register: (Long) -> Unit,
    ) {
        val activeReal = !preview && (state == "ringing" || state == "snoozed")
        if (triggerAt != storedAt && !activeReal) persistDeadline(triggerAt)
        register(triggerAt)
    }

    private val nfcDigestPattern = Regex("[0-9a-f]{64}")
    fun validNfcDigest(value: String) = nfcDigestPattern.matches(value)

    fun exitKind(type: String, mode: String): String? = when (type) {
        "dismissed" -> if (mode == "normal") "normal" else "challenge"
        "emergency_dismissed" -> "emergency"
        else -> null
    }

    /** Real alarms, including naps, stop only through an explicit action. */
    fun automaticStopDelay(alarmId: String, ringingSince: Long, now: Long): Long? =
        if (isPreviewId(alarmId)) (PREVIEW_RING_LIMIT_MS - (now - ringingSince))
            .coerceIn(1L, PREVIEW_RING_LIMIT_MS) else null

    /** Decisions only: the engine applies them without replacing the occurrence or snooze budget. */
    fun recoveryPlan(
        enabled: Boolean,
        state: String,
        nextAt: Long,
        ringingSince: Long,
        now: Long,
        clockChanged: Boolean = false,
        preview: Boolean = false,
        skipRinging: Boolean = false,
        oneShot: Boolean = false,
    ): RecoveryPlan {
        if (!enabled) return RecoveryPlan(RecoveryAction.IGNORE)
        if (state == "ringing") {
            if (preview && now - ringingSince >= PREVIEW_RING_LIMIT_MS) return RecoveryPlan(RecoveryAction.RESOLVE, event = "timed_out")
            if (skipRinging) return RecoveryPlan(RecoveryAction.IGNORE)
            return RecoveryPlan(RecoveryAction.REARM, now + 2_000L)
        }
        if (state !in setOf("scheduled", "snoozed")) return RecoveryPlan(RecoveryAction.IGNORE)
        if (state == "scheduled" && clockChanged && !preview && !oneShot &&
            now - nextAt !in 0L..MISSED_ALARM_GRACE_MS) return RecoveryPlan(RecoveryAction.NEXT_OCCURRENCE)
        if (nextAt > now) return RecoveryPlan(RecoveryAction.REARM, nextAt)
        // Snoozing is part of an already started wake-up, not a missed schedule.
        if (state == "snoozed" && !preview) return RecoveryPlan(RecoveryAction.REARM, now + 2_000L)
        return if (now - nextAt <= MISSED_ALARM_GRACE_MS) RecoveryPlan(RecoveryAction.REARM, now + 2_000L)
            else RecoveryPlan(RecoveryAction.RESOLVE, event = "missed")
    }

    /** New requests are strict; preview copies retain the safe defaults of legacy saved data. */
    fun challengeOptions(arguments: Map<*, *>, fromStoredConfiguration: Boolean = false): ChallengeOptions? {
        val kind = if (arguments.containsKey("challengeKind")) arguments["challengeKind"] else "math"
        val difficulty = if (arguments.containsKey("difficulty")) arguments["difficulty"] else "medium"
        val escalation = if (arguments.containsKey("escalateOnSnooze")) arguments["escalateOnSnooze"] else false
        val movingSnooze = if (arguments.containsKey("moveSnoozeButton")) arguments["moveSnoozeButton"] else false
        val validKind = kind is String && kind in setOf("math", "memory", "stroop", "sequence", "mirror", "captcha", "qr", "nfc", "shake", "maze", "flags", "mixed")
        val validDifficulty = difficulty is String && difficulty in setOf("easy", "medium", "hard", "extreme")
        if (fromStoredConfiguration) return ChallengeOptions(
            if (validKind) kind as String else "math",
            if (validDifficulty) difficulty as String else "medium",
            escalation as? Boolean ?: false,
            movingSnooze as? Boolean ?: false,
        )
        if (!validKind || !validDifficulty || escalation !is Boolean || movingSnooze !is Boolean) return null
        return ChallengeOptions(kind as String, difficulty as String, escalation, movingSnooze)
    }

    /** MethodChannel integers may arrive as Int or Long; never truncate a fractional delay. */
    fun testDelaySeconds(value: Any?): Int? {
        val seconds = when (value) {
            null -> 20L
            is Int -> value.toLong()
            is Long -> value
            else -> return null
        }
        return seconds.takeIf { it in 1L..60L }?.toInt()
    }

    /** A test cancellation must never accept an ordinary alarm identifier. */
    fun isPreviewId(id: String): Boolean = id.startsWith("preview:") && id.length > 8

    fun nextSnooze(now: Long, used: Int, minutes: Int, limit: Int): Snooze? {
        if (used < 0 || minutes !in 1..30 || limit !in 0..10 || used >= limit) return null
        return Snooze(used + 1, now + minutes * 60_000L)
    }

    fun nextBudgetSnooze(now: Long, used: Int, spentMinutes: Int, minutes: Int, budget: Int): Snooze? {
        if (used < 0 || spentMinutes < 0 || budget !in 0..300 || minutes !in 1..30 || minutes > budget - spentMinutes) return null
        return Snooze(used + 1, now + minutes * 60_000L, spentMinutes + minutes)
    }

    /** Calendar days, not 24-hour additions, preserve selected wall time across DST. */
    fun nextOccurrence(
        hour: Int,
        minute: Int,
        weekdays: Set<Int>,
        now: Long,
        zone: TimeZone = TimeZone.getDefault(),
    ): Long {
        require(hour in 0..23 && minute in 0..59 && weekdays.all { it in 1..7 })
        val base = Calendar.getInstance(zone).apply { timeInMillis = now }
        for (offset in 0..7) {
            val next = (base.clone() as Calendar).apply {
                add(Calendar.DAY_OF_YEAR, offset)
                set(Calendar.HOUR_OF_DAY, hour)
                set(Calendar.MINUTE, minute)
                set(Calendar.SECOND, 0)
                set(Calendar.MILLISECOND, 0)
            }
            val isoDay = (next.get(Calendar.DAY_OF_WEEK) + 5) % 7 + 1
            if ((weekdays.isEmpty() || isoDay in weekdays) && next.timeInMillis > now) return next.timeInMillis
        }
        error("No next occurrence")
    }
}
