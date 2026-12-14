package com.example.duman_messenger

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * JVM-only tests for [attributeWriteMessageId], the Increment 9 message-correlation rule.
 *
 * These pin the conservative attribution that prevents a cross-reconnect (stale) callback or timeout
 * from being falsely attributed to the current operation's message id, while preserving the I‑1a
 * behavior that a late callback on the SAME connection still reports its own id. No Android, GATT,
 * Handler, or payload is involved.
 */
class WriteCorrelationTest {

    @Test
    fun `no operation since last connect reports none`() {
        // Setup-phase timeout / pre-first-write callback: owner not present.
        assertEquals("none", attributeWriteMessageId(callbackIsOwner = true, ownerPresent = false, messageId = null))
        assertEquals("none", attributeWriteMessageId(callbackIsOwner = false, ownerPresent = false, messageId = 7))
    }

    @Test
    fun `owner-matching callback reports its retained message id`() {
        // In-flight or same-connection late callback after fail/close (I-1a retention preserved).
        assertEquals("1", attributeWriteMessageId(callbackIsOwner = true, ownerPresent = true, messageId = 1))
        assertEquals("255", attributeWriteMessageId(callbackIsOwner = true, ownerPresent = true, messageId = 255))
        assertEquals("65535", attributeWriteMessageId(callbackIsOwner = true, ownerPresent = true, messageId = 65535))
    }

    @Test
    fun `owner-present but id-unassigned callback reports none`() {
        // Defensive: owner set but no id assigned yet.
        assertEquals("none", attributeWriteMessageId(callbackIsOwner = true, ownerPresent = true, messageId = null))
    }

    @Test
    fun `cross-reconnect stale callback reports stale not the newer id`() {
        // The current connection owns id 42; a callback from an older connection must NOT show 42.
        assertEquals("stale", attributeWriteMessageId(callbackIsOwner = false, ownerPresent = true, messageId = 42))
        assertEquals("stale", attributeWriteMessageId(callbackIsOwner = false, ownerPresent = true, messageId = 1))
    }

    @Test
    fun `stale attribution never leaks the current id`() {
        for (id in listOf(1, 9, 17, 255, 65535)) {
            val stale = attributeWriteMessageId(callbackIsOwner = false, ownerPresent = true, messageId = id)
            assertEquals("stale", stale)
            // Guarantee the numeric id is not surfaced for a non-owner callback.
            org.junit.Assert.assertNotEquals(id.toString(), stale)
        }
    }
}
