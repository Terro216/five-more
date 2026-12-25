package dev.ilyamedve.fivemore

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant
import java.time.ZoneId
import java.util.TimeZone

class AlarmRulesTest {
    @Test fun registrationBindsBothOccurrenceAndDeadline() {
        val confirmation = AlarmRules.Registration("first", 12000L)
        assertTrue(confirmation.matches("first", 12000L))
        assertFalse(confirmation.matches("first", 13000L))
        assertFalse(confirmation.matches("second", 12000L))
        assertFalse(AlarmRules.Registration("", 0L).matches("", 0L))
    }

    @Test fun nfcNeedsAnExactLowercaseSha256Fingerprint() {
        assertEquals("nfc", AlarmRules.challengeOptions(mapOf("challengeKind" to "nfc"))?.kind)
        val sha = "0123456789abcdef".repeat(4)
        assertTrue(AlarmRules.validNfcDigest(sha))
        for (wrong in listOf("", "00112233", sha.uppercase(), sha + "0", sha.dropLast(1), sha + "\n")) {
            assertFalse(AlarmRules.validNfcDigest(wrong))
        }
    }

    @Test fun exitKindDoesNotInferACorrectAnswerFromAnEmergency() {
        assertEquals("normal", AlarmRules.exitKind("dismissed", "normal"))
        assertEquals("challenge", AlarmRules.exitKind("dismissed", "challenge"))
        assertEquals("emergency", AlarmRules.exitKind("emergency_dismissed", "challenge"))
        assertNull(AlarmRules.exitKind("snoozed", "challenge"))
        assertNull(AlarmRules.exitKind("missed", "normal"))
    }

    private fun at(value: String): Long = Instant.parse(value).toEpochMilli()
    private val utc = TimeZone.getTimeZone("UTC")

    @Test fun overlappingRealRingsStayInArrivalOrderThroughRecoveryAndClockChanges() {
        val first = AlarmRules.ringOrder("scheduled", 0, 0, 1000)
        val second = AlarmRules.ringOrder("scheduled", 0, first, 1000)
        val third = AlarmRules.ringOrder("scheduled", 0, second, 500)
        assertTrue(second > first)
        assertTrue(third > second)
        assertEquals(first, AlarmRules.ringOrder("ringing", first, third, 8000))
        val refired = AlarmRules.ringOrder("snoozed", first, third, 800)
        assertTrue(refired > third)
        val queue = listOf(
            AlarmRules.RingPosition("preview:test", 100),
            AlarmRules.RingPosition("a", second),
            AlarmRules.RingPosition("b", third),
            AlarmRules.RingPosition("z", first),
        )
        for (copies in listOf(queue, queue.reversed())) {
            assertEquals(listOf("z", "a", "b", "preview:test"), copies.sorted().map { it.id })
        }
    }

    @Test fun rewritingOneOfTwoLegacyRingsDoesNotChangeTheHeadAtEqualTimes() {
        val a = AlarmRules.RingPosition("a", 900)
        val b = AlarmRules.RingPosition("b", 900)
        assertEquals(listOf(a, b).minOrNull(), listOf(b, a).minOrNull())
    }

    @Test fun legacyChallengeConfigurationDoesNotOptIntoEscalation() {
        val defaults = AlarmRules.challengeOptions(emptyMap<String, Any>())!!
        assertEquals("math", defaults.kind)
        assertEquals("medium", defaults.difficulty)
        assertFalse(defaults.escalateOnSnooze)
        assertFalse(defaults.moveSnoozeButton)
        val legacy = AlarmRules.challengeOptions(mapOf("challengeKind" to "memory", "difficulty" to "hard"))!!
        assertEquals("memory", legacy.kind)
        assertEquals("hard", legacy.difficulty)
        assertFalse(legacy.escalateOnSnooze)
        assertFalse(legacy.moveSnoozeButton)
    }

    @Test fun configuredChallengeKeepsBaseDifficultyForEverySupportedKind() {
        for (kind in listOf("math", "memory", "stroop", "sequence", "mirror", "captcha", "qr", "shake", "maze", "flags", "mixed")) {
            for (escalate in listOf(false, true)) {
                val options = AlarmRules.challengeOptions(mapOf(
                    "challengeKind" to kind, "difficulty" to "easy", "escalateOnSnooze" to escalate,
                ))!!
                assertEquals(kind, options.kind)
                assertEquals("easy", options.difficulty)
                assertEquals(escalate, options.escalateOnSnooze)
            }
        }
    }

    @Test fun extremeDifficultySurvivesNativeConfigurationWithoutChangingLegacyLevels() {
        val extreme = AlarmRules.challengeOptions(mapOf("challengeKind" to "maze", "difficulty" to "extreme"))!!
        assertEquals("extreme", extreme.difficulty)
        assertEquals("maze", extreme.kind)
        assertFalse(extreme.escalateOnSnooze)
        assertEquals("hard", AlarmRules.challengeOptions(mapOf("difficulty" to "hard"))!!.difficulty)
    }

    @Test fun escalationRejectsTruthyStringsNumbersAndExplicitNull() {
        for (value in listOf("true", "false", 1, 0, 1L, 1.0, null)) {
            assertNull(AlarmRules.challengeOptions(mapOf("escalateOnSnooze" to value)))
        }
    }

    @Test fun movingSnoozeRequiresAnActualBooleanAndKeepsTheSavedChoice() {
        for (moving in listOf(false, true)) {
            val options = AlarmRules.challengeOptions(mapOf("moveSnoozeButton" to moving))!!
            assertEquals(moving, options.moveSnoozeButton)
        }
        for (value in listOf("true", "false", 1, 0, 1L, 1.0, null)) {
            assertNull(AlarmRules.challengeOptions(mapOf("moveSnoozeButton" to value)))
            assertFalse(AlarmRules.challengeOptions(mapOf("moveSnoozeButton" to value), fromStoredConfiguration = true)!!.moveSnoozeButton)
        }
    }

    @Test fun savedTextChallengeAndMovingSnoozeRemainAvailableInPreview() {
        for (kind in listOf("mirror", "captcha")) {
            val preview = AlarmRules.challengeOptions(mapOf(
                "challengeKind" to kind, "difficulty" to "hard",
                "escalateOnSnooze" to true, "moveSnoozeButton" to true,
            ), fromStoredConfiguration = true)!!
            assertEquals(kind, preview.kind)
            assertEquals("hard", preview.difficulty)
            assertTrue(preview.escalateOnSnooze)
            assertTrue(preview.moveSnoozeButton)
        }
    }

    @Test fun unknownOrCoercedChallengeOptionsAreRejectedBeforeScheduling() {
        for (value in listOf("", "unknown", "Sequence", true, 1, null)) {
            assertNull(AlarmRules.challengeOptions(mapOf("challengeKind" to value)))
        }
        for (value in listOf("", "expert", "Hard", true, 1, null)) {
            assertNull(AlarmRules.challengeOptions(mapOf("difficulty" to value)))
        }
    }

    @Test fun legacyPreviewFallbackDoesNotRejectAnExistingAlarmOrCoerceEscalation() {
        val legacy = mapOf("challengeKind" to "old-unknown-kind", "difficulty" to "hard", "escalateOnSnooze" to "true")
        assertNull(AlarmRules.challengeOptions(legacy))
        val preview = AlarmRules.challengeOptions(legacy, fromStoredConfiguration = true)!!
        assertEquals("math", preview.kind)
        assertEquals("hard", preview.difficulty)
        assertFalse(preview.escalateOnSnooze)
    }

    @Test fun testDelayAcceptsDefaultAndInclusiveIntegerBounds() {
        assertEquals(20, AlarmRules.testDelaySeconds(null))
        assertEquals(1, AlarmRules.testDelaySeconds(1))
        assertEquals(30, AlarmRules.testDelaySeconds(30L))
        assertEquals(60, AlarmRules.testDelaySeconds(60))
    }

    @Test fun testDelayRejectsOutOfRangeOrCoercedValues() {
        for (value in listOf(0, -1, 61, -5, Long.MAX_VALUE, 5.0, 5.9, "30", true)) {
            assertNull(AlarmRules.testDelaySeconds(value))
        }
    }

    @Test fun previewCancellationGuardRejectsRealOrEmptyIdentifiers() {
        assertTrue(AlarmRules.isPreviewId("preview:temporary-id"))
        for (id in listOf("", "preview:", "ordinary-id", "not-preview:temporary-id", " preview:temporary-id")) {
            assertFalse(AlarmRules.isPreviewId(id))
        }
    }

    @Test fun oneShotBeforeSelectedTimeUsesToday() {
        assertEquals(at("2026-10-13T07:30:00Z"), AlarmRules.nextOccurrence(7, 30, emptySet(), at("2026-10-13T07:29:59Z"), utc))
    }

    @Test fun exactCurrentTimeUsesTomorrowInsteadOfImmediateDuplicate() {
        assertEquals(at("2026-10-14T07:30:00Z"), AlarmRules.nextOccurrence(7, 30, emptySet(), at("2026-10-13T07:30:00Z"), utc))
    }

    @Test fun weekdaySelectionSkipsWeekend() {
        assertEquals(at("2026-10-19T07:30:00Z"), AlarmRules.nextOccurrence(7, 30, setOf(1, 2, 3, 4, 5), at("2026-10-16T09:00:00Z"), utc))
    }

    @Test fun onlyTodaySelectedCanAdvanceFullWeek() {
        assertEquals(at("2026-10-20T07:30:00Z"), AlarmRules.nextOccurrence(7, 30, setOf(2), at("2026-10-13T08:00:00Z"), utc))
    }

    @Test fun springTransitionKeepsWallClockHourAcrossShortDay() {
        val now = at("2026-03-28T08:00:00Z")
        val next = AlarmRules.nextOccurrence(7, 30, emptySet(), now, TimeZone.getTimeZone("Europe/Berlin"))
        assertEquals(at("2026-03-29T05:30:00Z"), next)
    }

    @Test fun nonexistentSpringTimeMovesForwardInLocalCalendar() {
        val next = AlarmRules.nextOccurrence(2, 30, emptySet(), at("2026-03-28T23:00:00Z"), TimeZone.getTimeZone("Europe/Berlin"))
        val local = Instant.ofEpochMilli(next).atZone(ZoneId.of("Europe/Berlin"))
        assertEquals(29, local.dayOfMonth)
        assertEquals(3, local.hour)
        assertEquals(30, local.minute)
    }

    @Test fun autumnOccurrenceDoesNotRescheduleSameCompletedOccurrence() {
        val zone = TimeZone.getTimeZone("Europe/Berlin")
        val first = AlarmRules.nextOccurrence(2, 30, emptySet(), at("2026-10-24T22:00:00Z"), zone)
        val next = AlarmRules.nextOccurrence(2, 30, emptySet(), first + 1, zone)
        val local = Instant.ofEpochMilli(next).atZone(ZoneId.of("Europe/Berlin"))
        assertEquals(26, local.dayOfMonth)
        assertEquals(2, local.hour)
    }

    @Test fun snoozingConsumesPersistedBudgetAndStopsAtLimit() {
        val first = AlarmRules.nextSnooze(1_000L, 0, 5, 3)!!
        assertEquals(1, first.used)
        assertEquals(301_000L, first.nextAt)
        val resumed = AlarmRules.nextSnooze(first.nextAt, first.used, 5, 3)!!
        val last = AlarmRules.nextSnooze(resumed.nextAt, resumed.used, 5, 3)!!
        assertEquals(3, last.used)
        assertEquals(901_000L, last.nextAt)
        assertNull(AlarmRules.nextSnooze(last.nextAt, last.used, 5, 3))
    }

    @Test fun disabledSnoozeAndCorruptValuesCannotGrantExtraTime() {
        assertNull(AlarmRules.nextSnooze(0, 0, 5, 0))
        assertNull(AlarmRules.nextSnooze(0, -1, 5, 3))
        assertNull(AlarmRules.nextSnooze(0, 0, 0, 3))
        assertNull(AlarmRules.nextSnooze(0, 10, 5, 3))
    }
    @Test fun fifteenMinutesAllowFifteenShortSnoozesAndSurviveRestoration() {
        var spent = 0
        for (used in 0 until 15) {
            val next = AlarmRules.nextBudgetSnooze(1_000L, used, spent, 1, 15)!!
            assertEquals(used + 1, next.used)
            spent = next.totalMinutes
        }
        assertEquals(15, spent)
        assertNull(AlarmRules.nextBudgetSnooze(1_000L, 15, spent, 1, 15))
        assertNull(AlarmRules.nextBudgetSnooze(1_000L, 1, 14, 5, 15))
        assertEquals(15, AlarmRules.nextBudgetSnooze(1_000L, 1, 14, 1, 15)!!.totalMinutes)
    }

    @Test fun invalidMinuteCountersCannotCreateMoreSnoozeTime() {
        assertNull(AlarmRules.nextBudgetSnooze(0, -1, 0, 1, 15))
        assertNull(AlarmRules.nextBudgetSnooze(0, 0, -1, 1, 15))
        assertNull(AlarmRules.nextBudgetSnooze(0, 0, 0, 31, 60))
        assertNull(AlarmRules.nextBudgetSnooze(0, 0, 0, 1, 0))
        assertNull(AlarmRules.nextBudgetSnooze(0, 0, 16, 1, 15))
    }

}
