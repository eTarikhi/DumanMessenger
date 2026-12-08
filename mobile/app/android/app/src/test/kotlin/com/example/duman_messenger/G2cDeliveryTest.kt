package com.example.duman_messenger

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * JVM-only tests for the platform-thread delivery primitives.
 *
 * They drive [G2cFramePipe] and [G2cStatusPublisher] with a captured `post` function, so
 * "the platform thread" is simulated deterministically: nothing runs until the test drains
 * the captured tasks. No Android class is touched here, so no device is required.
 */
class G2cDeliveryTest {
    /** Captures posted tasks so a test decides when (and how often) "main" runs them. */
    private class Postbox {
        val posts = mutableListOf<Runnable>()

        fun post(task: Runnable) {
            posts.add(task)
        }

        fun runAll() {
            while (posts.isNotEmpty()) posts.removeAt(0).run()
        }
    }

    private fun bytes(vararg values: Int): ByteArray = values.map { it.toByte() }.toByteArray()

    @Test
    fun `frames are delivered in enqueue order by one coalesced task`() {
        val box = Postbox()
        val batches = mutableListOf<List<G2cQueuedFrame>>()
        val pipe = G2cFramePipe(
            capacity = 8,
            post = box::post,
            onBatch = { batch ->
                // The production drain releases each frame before moving on; mirror that
                // so the "no payload retention" property is what is asserted below.
                batch.forEach { it.discard() }
                batches.add(batch)
            },
            onOverflow = { throw AssertionError("unexpected overflow") },
        )

        assertTrue(pipe.enqueue("client", 1, 3, bytes(1, 2, 3)))
        assertTrue(pipe.enqueue("server", 2, 2, bytes(4, 5)))
        assertTrue(pipe.enqueue("client", 3, 1, bytes(6)))

        // A burst of frames creates exactly one posted task, never one per frame.
        assertEquals(1, box.posts.size)
        assertEquals(3, pipe.pendingCount())

        box.runAll()

        assertEquals(1, batches.size)
        assertEquals(listOf(1, 2, 3), batches[0].map { it.type })
        assertEquals(listOf("client", "server", "client"), batches[0].map { it.role })
        assertEquals(0, pipe.pendingCount())
        // Payloads do not outlive delivery.
        for (queued in batches[0]) {
            assertArrayEquals(ByteArray(queued.size), queued.payload)
        }
    }

    @Test
    fun `a frame enqueued while the drain is pending is delivered by that drain`() {
        val box = Postbox()
        val batches = mutableListOf<List<G2cQueuedFrame>>()
        val pipe = G2cFramePipe(
            capacity = 4,
            post = box::post,
            onBatch = { batches.add(it) },
            onOverflow = { throw AssertionError("unexpected overflow") },
        )

        assertTrue(pipe.enqueue("client", 1, 1, bytes(1)))
        assertEquals(1, box.posts.size)
        assertTrue(pipe.enqueue("client", 2, 1, bytes(2)))
        // Coalescing still keeps a single drain in flight.
        assertEquals(1, box.posts.size)

        box.runAll()

        assertEquals(1, batches.size)
        assertEquals(listOf(1, 2), batches[0].map { it.type })
    }

    @Test
    fun `an overflow refuses the newest frame and reports once instead of dropping silently`() {
        val box = Postbox()
        val batches = mutableListOf<List<G2cQueuedFrame>>()
        var overflows = 0
        val pipe = G2cFramePipe(
            capacity = 2,
            post = box::post,
            onBatch = { batches.add(it) },
            onOverflow = { overflows += 1 },
        )

        assertTrue(pipe.enqueue("client", 1, 1, bytes(1)))
        assertTrue(pipe.enqueue("client", 2, 1, bytes(2)))

        val refused = bytes(3)
        assertFalse(pipe.enqueue("client", 3, 1, refused))

        // The refused payload is zeroed and the bounded queue is empty, never overflowing.
        assertArrayEquals(byteArrayOf(0), refused)
        assertEquals(0, pipe.pendingCount())

        box.runAll()

        assertEquals(1, overflows)
        assertTrue(batches.isEmpty())
    }

    @Test
    fun `reset invalidates queued work so a cancelled or paused pipe sees nothing`() {
        val box = Postbox()
        val batches = mutableListOf<List<G2cQueuedFrame>>()
        val pipe = G2cFramePipe(
            capacity = 2,
            post = box::post,
            onBatch = { batches.add(it) },
            onOverflow = { throw AssertionError("unexpected overflow") },
        )

        val payload = bytes(7, 8)
        assertTrue(pipe.enqueue("client", 1, 2, payload))
        val generation = pipe.currentGeneration()

        pipe.reset()

        assertEquals(generation + 1, pipe.currentGeneration())
        assertEquals(0, pipe.pendingCount())
        assertArrayEquals(byteArrayOf(0, 0), payload)

        // The already-posted drain finds nothing to deliver.
        box.runAll()
        assertTrue(batches.isEmpty())
    }

    @Test
    fun `a connection reset drops frames queued for the previous connection`() {
        val box = Postbox()
        val batches = mutableListOf<List<G2cQueuedFrame>>()
        val pipe = G2cFramePipe(
            capacity = 4,
            post = box::post,
            onBatch = { batches.add(it) },
            onOverflow = { throw AssertionError("unexpected overflow") },
        )

        val old = bytes(1)
        assertTrue(pipe.enqueue("client", 1, 1, old))
        pipe.reset()
        assertTrue(pipe.enqueue("client", 2, 1, bytes(2)))

        box.runAll()

        assertEquals(1, batches.size)
        assertEquals(listOf(2), batches[0].map { it.type })
    }

    @Test
    fun `status publishes inline on the platform thread and coalesces elsewhere`() {
        val box = Postbox()
        var onPlatform = false
        var publishes = 0
        val publisher = G2cStatusPublisher(
            isPlatformThread = { onPlatform },
            post = box::post,
            publish = { publishes += 1 },
        )

        // Off-platform: repeated requests collapse into a single pending publish.
        publisher.request()
        publisher.request()
        publisher.request()
        assertEquals(1, box.posts.size)
        assertEquals(0, publishes)

        box.runAll()
        assertEquals(1, publishes)

        // On the platform thread the sink is fed directly and no task is queued.
        onPlatform = true
        publisher.request()
        assertEquals(2, publishes)
        assertTrue(box.posts.isEmpty())
    }

    @Test
    fun `a coalesced status publish reads the latest state`() {
        val box = Postbox()
        var state = "disconnected"
        val published = mutableListOf<String>()
        val publisher = G2cStatusPublisher(
            isPlatformThread = { false },
            post = box::post,
            publish = { published.add(state) },
        )

        publisher.request()
        state = "service_ready"
        publisher.request()

        box.runAll()

        // Coalescing can never publish a superseded fact.
        assertEquals(listOf("service_ready"), published)
    }
}
