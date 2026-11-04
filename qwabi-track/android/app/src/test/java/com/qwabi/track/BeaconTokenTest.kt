package com.qwabi.track

import org.junit.Assert.assertEquals
import org.junit.Test

class BeaconTokenTest {
    /**
     * Fixed cross-language vector. The same assertion exists in the Supabase test
     * (supabase/tests/core_test.sql) and was independently reproduced in Node, so
     * all three implementations agree on the wire format.
     *   secret = 32 bytes of 0x0b, bucket = 1892160000
     */
    @Test
    fun matchesBackendVector() {
        val secret = ByteArray(32) { 0x0b }
        assertEquals("ace239eb5711cd672796b50c", BeaconToken.tokenHex(secret, 1892160000L))
    }

    @Test
    fun bucketRotatesEvery15Minutes() {
        assertEquals(0L, BeaconToken.bucketFor(0))
        assertEquals(0L, BeaconToken.bucketFor(899))
        assertEquals(1L, BeaconToken.bucketFor(900))
        assertEquals(2L, BeaconToken.bucketFor(1800))
    }

    @Test
    fun hexRoundTrips() {
        val b = BeaconToken.fromHex("00112233445566778899aabb")
        assertEquals("00112233445566778899aabb", BeaconToken.hex(b))
        assertEquals(12, b.size)
    }
}
