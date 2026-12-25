package dev.ilyamedve.fivemore

/** Emergency/timeout silence must not depend on history or schedule writes succeeding. */
object AlarmSafety {
    /** Failed Android commits may already be visible through getString.
     * Retain a coherent pair until we can replace both values on disk. */
    data class Snapshot(val alarms: String?, val events: String?)

    class WriteRecovery {
        var pending: Snapshot? = null
            private set

        fun persist(previous: Snapshot, next: Snapshot, liveRing: Boolean, commit: (Boolean) -> Boolean) {
            try {
                check(commit(pending != null)) { "Cannot persist alarm state" }
                pending = null
            } catch (error: Exception) {
                // Starting a verified alarm must be fail-audible. A failed
                // snooze/dismissal must leave controls and playback intact.
                pending = if (liveRing) next else previous
                throw error
            }
        }
    }

    /** Recovery may resolve a ring without a dismiss action. Never start media from a boot receiver,
     * and never interpret unreadable state as proof that a currently playing alarm may be stopped. */
    fun stopRecoveredPlaybackIfIdle(hasRingingAlarm: () -> Boolean, stopPlayback: () -> Unit) {
        if (!hasRingingAlarm()) stopPlayback()
    }

    fun <T> resolveOrSilence(
        operation: () -> T,
        silenceWithoutPersistence: () -> Unit,
        failure: (Exception) -> T,
    ): T = try {
        operation()
    } catch (error: Exception) {
        silenceWithoutPersistence()
        failure(error)
    }
}
