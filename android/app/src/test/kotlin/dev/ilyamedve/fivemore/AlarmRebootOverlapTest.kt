package dev.ilyamedve.fivemore

import dev.ilyamedve.fivemore.AlarmRules.Registration
import dev.ilyamedve.fivemore.AlarmRules.RingPosition
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class AlarmRebootOverlapTest {
    private val now = 1_800_000_000_000L
    private val yesterday = now - 86_400_000L

    @Test fun bootAndPlaybackRetriesCanResumeRealWakeUpsOnReadOnlyStorage() {
        for (state in listOf("ringing", "snoozed")) {
            val saved = if (state == "ringing") 0L else yesterday
            val boot = AlarmRules.recoveryPlan(
                enabled = true, state = state, nextAt = saved, ringingSince = yesterday, now = now,
            )
            assertEquals(AlarmRules.RecoveryAction.REARM, boot.action)
            assertNull(boot.event)
            val scheduled = mutableListOf<Long>()
            fun rearm(trigger: Long) = AlarmRules.rearm(
                state, false, saved, trigger,
                persistDeadline = { error("Storage full") },
                register = { scheduled.add(it) },
            )
            rearm(boot.nextAt)
            assertEquals(listOf(now + 2_000L), scheduled)
            if (state == "ringing") {
                rearm(now + 60_000L)
                assertEquals(now + 60_000L, scheduled.last())
            }
        }
    }

    @Test fun changedSchedulesAndPreviewsStillRequireTheWriteBeforeRegistration() {
        for ((state, preview) in listOf("scheduled" to false, "ringing" to true, "snoozed" to true)) {
            var registered = false
            assertThrows(IllegalStateException::class.java) {
                AlarmRules.rearm(
                    state, preview, yesterday, now + 2_000L,
                    persistDeadline = { error("Storage full") },
                    register = { registered = true },
                )
            }
            assertFalse(registered)
        }
    }

    @Test fun secondBootBroadcastSupersedesFirstAndCannotReviveAFinishedOrResnoozedRing() {
        val first = Registration("wake-a", 0L, now + 2_000L, 3)
        val second = first.copy(triggerAt = now + 2_500L)
        fun valid(
            intent: Registration, at: Long = now + 2_500L,
            latest: Registration? = second, occurrence: String = "wake-a",
            generation: Int = 3, state: String = "ringing",
        ) = intent.acceptsFire(occurrence, 0L, generation, state, false, at, latest)

        assertFalse(valid(first))
        assertFalse(valid(second, at = now + 1_499L))
        assertTrue(valid(second, at = now + 1_500L))
        // The process may die between setAlarmClock and onReceive.
        assertTrue(valid(second, latest = null))
        assertFalse(valid(second, latest = null, state = "disabled"))
        assertFalse(valid(second, latest = null, occurrence = "wake-b"))
        assertFalse(valid(second, latest = null, generation = 4))
        assertFalse(valid(second.copy(generation = null), latest = null))
        assertFalse(second.acceptsFire("wake-a", 0L, 3, "ringing", true, now + 3_000L, null))
        assertEquals(AlarmRules.RecoveryAction.IGNORE,
            AlarmRules.recoveryPlan(false, "disabled", 0L, yesterday, now).action)
    }

    @Test fun overdueSnoozeKeepsItsOwnDeadlineAndCannotConsumeTheSameDeliveryTwice() {
        val last = AlarmRules.nextBudgetSnooze(yesterday, 2, 9, 5, 15)!!
        val retry = Registration("wake-a", last.nextAt, now + 2_000L, last.used)
        assertTrue(retry.acceptsFire("wake-a", last.nextAt, last.used, "snoozed", false, now + 2_000L, null))
        assertFalse(retry.acceptsFire("wake-a", last.nextAt + 1, last.used, "snoozed", false, now + 2_000L, null))
        // First firing changes the stored deadline to zero. A duplicate
        // from the same PendingIntent must not start another generation.
        assertFalse(retry.acceptsFire("wake-a", 0L, last.used, "ringing", false, now + 2_001L, null))
        assertNull(AlarmRules.nextBudgetSnooze(now, last.used, last.totalMinutes, 2, 15))
        val finalMinute = AlarmRules.nextBudgetSnooze(now, last.used, last.totalMinutes, 1, 15)!!
        assertEquals(4, finalMinute.used)
        assertEquals(15, finalMinute.totalMinutes)
        val legacy = Registration("wake-a", last.nextAt)
        assertTrue(legacy.acceptsFire("wake-a", last.nextAt, last.used, "snoozed", false, now, null))
        assertFalse(legacy.acceptsFire("wake-a", last.nextAt, last.used, "snoozed", false, now, retry))
    }

    @Test fun preemptedPreviewCannotSuppressEitherRealRingAfterReboot() {
        val preview = RingPosition("preview:test", yesterday)
        val a = RingPosition("z", yesterday + 1)
        val b = RingPosition("a", yesterday + 2)
        val queue = listOf(preview, b, a).sorted()
        assertEquals(listOf(a, b, preview), queue)
        for (entry in queue) {
            val test = AlarmRules.isPreviewId(entry.id)
            val boot = AlarmRules.recoveryPlan(true, "ringing", 0L, yesterday, now, preview = test)
            if (test) {
                assertEquals("timed_out", boot.event)
            } else {
                assertEquals(AlarmRules.RecoveryAction.REARM, boot.action)
                assertNull(AlarmRules.automaticStopDelay(entry.id, yesterday, now))
                assertEquals(entry.order, AlarmRules.ringOrder("ringing", entry.order, b.order, now))
            }
        }
        val refired = a.copy(order = AlarmRules.ringOrder("snoozed", a.order, b.order, now))
        assertEquals(listOf(b, refired), listOf(refired, b).sorted())
        val oldQuiet = AlarmAudioRules.remaining(100L, 20_000L, 11, 12)
        assertEquals(0L, oldQuiet)
        assertEquals(1f, AlarmAudioRules.level(60_000L, 60, oldQuiet, null, false), 0f)
    }
}
