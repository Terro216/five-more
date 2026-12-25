package dev.ilyamedve.fivemore

import org.junit.Assert.*
import org.junit.Test

class TagFingerprintTest {
    @Test fun onlyStableNonEmptyIdsCanBePaired() {
        assertNull(TagFingerprint.of(null))
        assertNull(TagFingerprint.of(byteArrayOf()))
        val tag = byteArrayOf(1, 0, -1, 28)
        val digest = TagFingerprint.of(tag)
        assertEquals(digest, TagFingerprint.of(tag.clone()))
        assertNotEquals(digest, TagFingerprint.of(tag.reversedArray()))
        assertTrue(AlarmRules.validNfcDigest(requireNotNull(digest)))
    }
}
