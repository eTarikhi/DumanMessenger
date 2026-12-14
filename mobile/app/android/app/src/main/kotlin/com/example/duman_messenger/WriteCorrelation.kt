package com.example.duman_messenger

/**
 * Pure, Android-free message-id attribution for a G2-C client write-path callback or timeout
 * (Increment 9).
 *
 * Android's `onCharacteristicWrite` carries no application-defined operation token — only the
 * `BluetoothGatt` instance. So the client ties its last-attempted outbound message id to the GATT
 * instance that owns it, and attributes events as follows:
 *
 * - No operation has been attempted since the last [G2cGattLink.connect] (`ownerPresent == false`)
 *   → `none`. This covers setup-phase timeouts and any callback before the first write.
 * - The callback/timeout belongs to the owning connection (`callbackIsOwner == true`) → the retained
 *   [messageId], or `none` if it was never assigned. This preserves the I‑1a behavior where a late
 *   callback on the SAME connection still reports the operation it belongs to.
 * - The callback/timeout belongs to a DIFFERENT (older) connection → `stale`. This prevents a
 *   cross-reconnect callback from being falsely attributed to the current operation's id.
 *
 * The value is one of a decimal message id, `none`, or `stale` — bounded and privacy-safe.
 */
internal fun attributeWriteMessageId(callbackIsOwner: Boolean, ownerPresent: Boolean, messageId: Int?): String =
    if (!ownerPresent) "none"
    else if (callbackIsOwner) (messageId?.toString() ?: "none")
    else "stale"
