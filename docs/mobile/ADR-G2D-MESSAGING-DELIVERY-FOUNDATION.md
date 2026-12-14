# ADR: G2-D messaging delivery foundation (local idempotency and honest lifecycle)

- **Status:** Accepted for TEST-ONLY local scope. This ADR records the *current* message/delivery
  reality, the *safe* delivery foundation implemented in Increment 10, and the *design* of the future
  secure-messaging/delivery protocol. It authorizes **no** transport, cryptographic session, handshake,
  message encryption, replay-protection, or delivery/ack feature. The cryptographic protocol design
  lives in [SECURITY-ARCHITECTURE.md](SECURITY-ARCHITECTURE.md), the full threat model in
  [THREAT-MODEL.md](THREAT-MODEL.md), and the protocol/provider decision in
  [G2-D-ARCHITECTURE-DECISION.md](G2-D-ARCHITECTURE-DECISION.md) — this ADR does not restate them.
- **Date:** 2026-12-14
- **Baseline:** branch `qwen` @ `0df5cf8` (Increment 9). Android is the implemented/validated platform;
  iOS is intended but not implemented or validated.
- **Scope boundary:** design allowed, activation not. No BLE wire-format change, no new crypto
  dependency, no new primitive, no identity/binding format change, no replay counter, no handshake,
  no session/transport key derivation, no message encryption. `authenticated`, encrypted-in-transit,
  end-to-end-encrypted, secure-delivery, replay-protected, and forward-secrecy remain **false**.

## 1. Why this ADR exists

The G2-C/G2-D BLE work hardened the *transport* (MTU-gated writes, single-in-flight, connection
generation, callback synchronization) and passed two-device validation. But the **message layer is
local-only**: there is no path from a stored message to a BLE frame, and the app deliberately exposes
no delivery state. Increment 10 documents that reality precisely, adds the one safe, independent
delivery-layer primitive that does not require crossing the security boundary (idempotent,
deduplicating local insertion keyed on a stable message id), and lays out the staged design for the
future send/ack path so it can be reviewed before any owner authorization.

## 2. Current message path (as implemented — source-traced)

```
User composes text in ConversationDetailScreen
        |  "Save locally" (never "Send")
        v
G2dMessageRepository.append(conversationId, body)
        |  trim + length validation; fresh stable id from Random.secure() (32 hex);
        |  createdAtMillis from the injected clock; localStatus = storedLocally
        v
G2dMessageRepository.insert(message)   <-- single serialized write path (this increment)
        |  dedup on id; add; store.save(all)
        v
G2dKeystoreMessageStore.save  (4th encrypted slot: dir "messages", alias "g2d.messages.v1")
        |  AES-256-GCM, fresh iv per write, generation-bound AAD, two alternating slots
        |  written temp->rename, highest authenticating generation wins
        v
Persisted on THIS device.  (STOP — there is no transport submission.)
```

The G2-C BLE frame path (`g2c_frame_channel.dart`, `G2cGattLink`, `G2cGattServer`) is a **separate,
test-only diagnostic transport**. It is not connected to `G2dMessage`. The link session's
`noteFrameSent()` explicitly counts a locally queued test frame and is documented as "not delivery
evidence." No application message is ever handed to it.

### 2.1 The seven delivery events, and which are real today

| Event | Meaning | Implemented today? |
|---|---|---|
| Created | A message object exists in memory | Yes |
| Persisted locally | The encrypted local store accepted the write | Yes (`localStatus = storedLocally`) |
| Accepted by local transport API | A send call returned success | **No — no send path** |
| Frame transmitted / accepted by remote BLE stack | Controller-level send | **No** (and not observable at app layer even if wired) |
| Received by remote application | Peer app delivered the frame | **No** |
| Persisted by remote application | Peer stored the message | **No** |
| Acknowledged by remote application | Peer app confirmed receipt | **No** |

These are **not** equivalent and must never be collapsed. A `storedLocally` message says only that the
bytes are on this device. There is no `sent`, `delivered`, `read`, `acknowledged`, `signature`,
`ciphertext`, `recipient`, or `route` field, by design: a field standing in for a non-existent
capability is a claim the app could later act on.

## 3. Threat assessment for the delivery layer (this increment)

The full protocol threat register is in [THREAT-MODEL.md](THREAT-MODEL.md); this table covers only the
message/delivery layer that Increment 10 touches.

| Threat | Current status | Mechanism / note |
|---|---|---|
| Duplicate local insertion of the same logical message (retry) | **Prevented** | `insert` is idempotent on the stable id: identical message → no-op; no second row |
| Retry silently creating a *new* logical message | **Prevented** | A caller-supplied stable id survives persistence/reload; `insert` keys on it |
| Same id reused for *different* content (collision/bug) | **Rejected** | `insert` throws `G2dMessageException`; an id is never silently reassigned |
| Malformed / hostile persisted record | **Detected, fail-closed** | Strict `G2dMessage.fromMap` (version, id shape, body bounds, whitespace, positive timestamp); whole-document-or-nothing decode |
| Damaged store overwritten by a later write | **Prevented** | A store that fails to decode is never written through (`load` throws before `save`) |
| Concurrent UI writes racing one store | **Serialized** | `_serialize` tail-chain; one insertion at a time |
| Process termination / restart | **Survives** (persistent slot) or is honestly reported (`isPersistent == false` for the in-memory store) | Storage envelope is crash-safe (temp+rename, generation AAD) |
| Local storage exposure | **Partially mitigated** | Keystore-backed AES-256-GCM at rest; not a claim about a compromised endpoint |
| Disconnection / reconnection mid-delivery | **Not applicable** | No message transport exists; BLE link lifecycle is covered by G2-C/G2-D |
| Message replay / duplicate *remote* delivery | **Not addressed** | Requires a stable wire packet id + a real receiving-app dedup — future, owner-authorized |
| Unauthenticated transport / active network attacker | **Not addressed** | No transport; future protocol in SECURITY-ARCHITECTURE.md |
| Identity change / peer-key rotation | **Not addressed at message layer** | Owned by G2-D identity/binding design |

## 4. What was implemented (and tested)

- **`G2dMessageRepository.insert(G2dMessage)`** — idempotent, deduplicating local insertion keyed on the
  stable message id (store / no-op-on-identical / reject-on-conflict).
- **`append()` refactored** to build the message and route it through the single `insert` write path,
  so append and a future retry share one serialized, dedup-aware insertion point.
- The stable, CSPRNG-generated message id (`Random.secure()`, 32 hex chars) already existed and is
  preserved across persistence/reload; no new persisted field was added, so **no migration** and full
  backward compatibility with existing stored records.
- Focused JVM-free Dart tests added (see §7).

**Not** added, deliberately: any transport submission, `transportAccepted`/`delivered`/`read` state,
acknowledgement, dedup at the receiving app, a wire packet id, a replay counter, encryption, or a
handshake. Those require the send path and/or cross the security boundary (§5, §6).

## 5. Transport reliability vs cryptographic security (kept distinct)

- **Transport reliability** (G2-C/G2-D BLE): bounded frames, MTU-gated writes, single-in-flight,
  connection generation, callback synchronization, crash-safe local persistence. Reliability is not
  confidentiality, integrity, or authenticity.
- **Cryptographic security** (future): peer authentication, authenticated key agreement, session keys,
  message encryption/integrity, replay protection, forward secrecy. **None implemented.** A successful
  BLE `onCharacteristicWrite` proves only local controller acceptance — never remote application
  receipt, and never authenticity. This ADR forbids conflating them.

## 6. Designed, not implemented — the future delivery/protocol path

Each item below is a design pointer, not a change. The cryptographic protocol specifics (identity
binding, Noise/ratchet selection, COSE binding, SAS, rotation/revocation) are owned by
[SECURITY-ARCHITECTURE.md](SECURITY-ARCHITECTURE.md), [IDENTITY-AND-KEYS.md](IDENTITY-AND-KEYS.md),
and [G2-D-ARCHITECTURE-DECISION.md](G2-D-ARCHITECTURE-DECISION.md); this section adds only the
messaging/delivery-lifecycle layer that sits on top.

For every future component, before implementation, the owner/security reviewer must specify: security
objective, threat addressed, required inputs and trust assumptions, failure behavior, persistence
requirements, compatibility/migration impact, and the tests/evidence required before release. Prefer
established, reviewed standards/libraries over a custom protocol.

1. **Delivery lifecycle states.** Introduce `pending → transportAccepted → (failed)` only when a real
   send path exists, and `delivered`/`read` **only** when a verifiable remote application
   acknowledgement exists. A local transport acceptance must never be rendered as remote delivery.
2. **Send path and wire format.** Any message→BLE submission changes the wire format and is therefore
   out of scope here; it requires a separate, authorized increment.
3. **Stable wire packet id + dedup.** A stable, opaque, per-message id (distinct from the local
   `G2dMessage.id`) for duplicate suppression at each hop and at the recipient; visible to relays, so
   not identity-hiding.
4. **Acknowledgement semantics.** An ack must originate from the remote *application* layer, correlated
   to (connection generation, message id). A BLE write callback is not an ack.
5. **Stale-callback isolation on the send path.** A future transport callback that updates message
   status must be guarded so a late/stale callback cannot mark a newer attempt (or another message)
   delivered — mirroring the native gatt-instance + `writeOwner`/generation pattern proven in
   Increments 8–9.
6. **Replay protection.** Counters/nonces/ratchet state — crosses the security boundary; deferred.
7. **Encryption / integrity / forward secrecy / rotation / recovery.** Deferred to the reviewed
   protocol in the referenced docs.
8. **Offline delivery, reconnection, multi-device, version negotiation / downgrade resistance.**
   Open protocol decisions; see SECURITY-ARCHITECTURE.md §7 and G2-D-ARCHITECTURE-DECISION.md §10.

## 7. Staged implementation strategy

- **Stage 1 (this increment, done):** local idempotent insertion + dedup + honest lifecycle + tests +
  this ADR. No transport, no crypto.
- **Stage 2 (owner-authorized):** a real send path (wire-format change), a `transportAccepted` state,
  explicit retry preserving the logical id, and stale-callback isolation. No automatic reconnect.
- **Stage 3 (owner + independent security review):** authenticated key agreement + session keys +
  message encryption/integrity + replay protection. Crosses the current security boundary.
- **Stage 4:** remote application acknowledgement → `delivered`/`read`, dedup at the recipient,
  rotation/revocation, multi-device.

## 8. Tests performed and not performed

- **Performed (Dart, device-free):** `flutter analyze`; `flutter test test/message_foundation_test.dart`
  — covering idempotent insert, no-duplicate-on-retry, conflict rejection, persistence/reload survival,
  and the existing honest-UI/strict-codec/damaged-store suites. Exact results in the increment report.
- **Not performed:** Android Kotlin compile/unit tests (no native code changed this increment); the
  physical two-device runner, ADB, APK build/install, and any HCI/BTSnoop capture (no production BLE
  change is in scope); any protocol/security evidence — the future protocol is design-only.

## 9. Limitations, risks, and owner decisions required

- The app is **not** secure messaging and is **not** end-to-end encrypted; it must not be described as
  either. Messages never leave the device.
- The delivery lifecycle today has no transport states because there is no transport; adding any would
  be a false claim.
- Owner/security review must approve, before Stage 2+: the send-path wire format, the protocol and
  provider selection, platform secure-hardware support for the chosen algorithms on the API-27/API-31
  matrix, first-contact verification UX, and the ack/dedup/replay semantics.
- iOS remains unimplemented and unvalidated.
