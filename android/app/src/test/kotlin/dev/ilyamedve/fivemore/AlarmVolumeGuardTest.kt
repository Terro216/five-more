package dev.ilyamedve.fivemore

import org.junit.Assert.*
import org.junit.Test

class AlarmVolumeGuardTest {
    private class Stream(initial: Int, override val maximum: Int = 7) : AlarmStream {
        override var adjustable = true
        override val minimum = 0
        var denyVolume = false
        var denyStorage = false
        val writes = mutableListOf<Int>()
        override var pendingRestore: RaisedAlarmVolume? = null
            set(value) {
                field = value
                // SharedPreferences can update memory before the disk commit fails.
                if (denyStorage) throw IllegalStateException()
            }
        override var index = initial
            set(value) {
                if (denyVolume) throw SecurityException()
                writes.add(value)
                field = value
            }
    }

    @Test fun raisesZeroRechecksManualReductionAndRestoresAfterServiceRestart() {
        val stream = Stream(0)
        val guard = AlarmVolumeGuard(stream)
        guard.enforce()
        guard.enforce()
        assertEquals(listOf(4), stream.writes)
        stream.index = 1
        AlarmVolumeGuard(stream).enforce()
        assertEquals(4, stream.index)
        assertEquals(RaisedAlarmVolume(0, 4), stream.pendingRestore)
        AlarmVolumeGuard(stream).restore()
        assertEquals(0, stream.index)
        assertNull(stream.pendingRestore)
    }

    @Test fun neverLowersAnAlreadyAudibleOrUserRaisedLevel() {
        val stream = Stream(6, 8)
        val guard = AlarmVolumeGuard(stream)
        guard.enforce()
        guard.restore()
        assertTrue(stream.writes.isEmpty())
        stream.index = 2
        guard.enforce()
        stream.index = 7
        guard.restore()
        assertEquals(7, stream.index)
        assertNull(stream.pendingRestore)
    }

    @Test fun respectsFixedVolumeAndRetriesRestorationAfterPolicyAllowsIt() {
        val stream = Stream(1)
        val guard = AlarmVolumeGuard(stream)
        stream.adjustable = false
        guard.enforce()
        assertTrue(stream.writes.isEmpty())
        stream.adjustable = true
        guard.enforce()
        stream.denyVolume = true
        guard.restore()
        assertNotNull(stream.pendingRestore)
        stream.denyVolume = false
        guard.restore()
        assertEquals(1, stream.index)
    }

    @Test fun storageOrPlatformFailureDoesNotRaiseUnrecoverableVolume() {
        val stream = Stream(0)
        val guard = AlarmVolumeGuard(stream)
        stream.denyStorage = true
        guard.enforce()
        guard.enforce()
        assertTrue(stream.writes.isEmpty())
        stream.denyStorage = false
        stream.denyVolume = true
        guard.enforce()
        assertTrue(stream.writes.isEmpty())
        assertNull(stream.pendingRestore)
        stream.denyVolume = false
        stream.index = 4
        guard.restore()
        assertEquals(4, stream.index)
    }
}
