package com.example.duman_messenger

import java.util.concurrent.atomic.AtomicBoolean

/**
 * One inbound TEST-ONLY frame waiting for delivery on the platform thread.
 *
 * [payload] is a private copy owned by the queue. Every path that ends without delivery
 * (reset, cancellation, overflow, teardown) zeroes it, so bytes are not retained longer
 * than necessary.
 */
internal class G2cQueuedFrame(
    val role: String,
    val type: Int,
    val size: Int,
    val payload: ByteArray,
    val generation: Int,
) {
    private var released = false

    /** Zeroes the payload on any path that ends without (or after) delivery. */
    fun discard() {
        synchronized(this) {
            if (!released) {
                released = true
                payload.fill(0)
            }
        }
    }
}

/**
 * Strictly bounded FIFO between BLE callback threads and the platform thread.
 *
 * Properties this type guarantees:
 * * at most one drain task is ever posted, so a burst of frames cannot create an
 *   unbounded number of Runnables;
 * * enqueueing never blocks and never waits for the platform thread — a callback copies
 *   the payload, appends it and returns;
 * * delivery order is FIFO, so the consumer can number frames in delivery order;
 * * [reset] invalidates everything queued so far (generation bump plus queue clear), which
 *   is what cancellation, pause, destruction and connection/role reset use;
 * * an overflow is reported once per drain through [onOverflow] instead of dropping
 *   frames silently.
 */
internal class G2cFramePipe(
    private val capacity: Int,
    private val post: (Runnable) -> Unit,
    private val onBatch: (List<G2cQueuedFrame>) -> Unit,
    private val onOverflow: () -> Unit,
) {
    private val lock = Any()
    private val queue = ArrayDeque<G2cQueuedFrame>()
    private var generation = 0
    private var scheduled = false
    private var overflowed = false

    private val drainTask = Runnable { drain() }

    /**
     * Appends one frame. Returns false when the frame was refused because the queue was
     * full; the refusal is reported once by the next drain through [onOverflow].
     */
    fun enqueue(role: String, type: Int, size: Int, payload: ByteArray): Boolean {
        var schedule = false
        var accepted = true
        synchronized(lock) {
            if (queue.size >= capacity) {
                // Refuse the newest frame and drop what is already pending: the bounded
                // queue never grows, and the loss is reported rather than swallowed.
                zeroQueueLocked()
                payload.fill(0)
                overflowed = true
                accepted = false
            } else {
                queue.addLast(G2cQueuedFrame(role, type, size, payload, generation))
            }
            if (!scheduled) {
                scheduled = true
                schedule = true
            }
        }
        if (schedule) post(drainTask)
        return accepted
    }

    /** Drops pending work and invalidates it for good; payloads are zeroed. */
    fun reset() {
        synchronized(lock) {
            generation += 1
            zeroQueueLocked()
            overflowed = false
        }
    }

    fun pendingCount(): Int = synchronized(lock) { queue.size }

    fun currentGeneration(): Int = synchronized(lock) { generation }

    private fun zeroQueueLocked() {
        while (queue.isNotEmpty()) {
            queue.removeFirst().payload.fill(0)
        }
    }

    private fun drain() {
        val batch = ArrayList<G2cQueuedFrame>()
        var overflow = false
        synchronized(lock) {
            scheduled = false
            overflow = overflowed
            overflowed = false
            while (queue.isNotEmpty()) batch.add(queue.removeFirst())
        }
        if (overflow) {
            for (frame in batch) frame.payload.fill(0)
            onOverflow()
            return
        }
        if (batch.isEmpty()) return
        // Anything enqueued under an older generation belongs to a connection that has
        // already been torn down; it must never reach Dart.
        val current = synchronized(lock) { generation }
        val live = ArrayList<G2cQueuedFrame>(batch.size)
        for (frame in batch) {
            if (frame.generation == current) live.add(frame) else frame.payload.fill(0)
        }
        if (live.isEmpty()) return
        onBatch(live)
    }
}

/**
 * Coalescing publisher for the status EventChannel.
 *
 * The status sink may only be fed from the platform thread, while status facts are also
 * produced on BLE callback threads. [request] publishes inline when already on the
 * platform thread and otherwise schedules at most one pending publish; the pending task
 * reads the latest state, so coalescing cannot publish stale facts and cannot queue an
 * unbounded number of tasks.
 */
internal class G2cStatusPublisher(
    private val isPlatformThread: () -> Boolean,
    private val post: (Runnable) -> Unit,
    private val publish: () -> Unit,
) {
    private val queued = AtomicBoolean(false)

    fun request() {
        if (isPlatformThread()) {
            publish()
            return
        }
        if (!queued.compareAndSet(false, true)) return
        post(
            Runnable {
                queued.set(false)
                publish()
            },
        )
    }
}
