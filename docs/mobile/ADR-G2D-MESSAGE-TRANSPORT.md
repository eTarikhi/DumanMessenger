# ADR-G2D-MESSAGE-TRANSPORT — Application Message Transport & Delivery Protocol Foundation (Increment 11)

- Status: Accepted — implementation, local validation, and the single physical two-device run all complete and passing (run `20261215-035845`, RESULT: PASS; see §11).
- Date: 2026-12-14
- Branch: `qwen`
- Builds on: ADR-G2D-MESSAGING-DELIVERY-FOUNDATION (Increment 10, idempotent local insertion),
  ADR-G2-C-ANDROID-SECURE-BLE-LINK (transport, MTU gate, callback threading/generation),
  SECURITY-ARCHITECTURE.md, THREAT-MODEL.md (referenced, not duplicated)

## 1. Context and scope

Increment 10 delivered a local-only, idempotent message foundation with **no** message→BLE send
path. Increment 11 connects that foundation to the existing G2-C BLE transport so a message can be
sent to a peer application and acknowledged, with honest delivery semantics, durable retry, and
strict lifecycle isolation.

**Absolute boundary (unchanged from the task):** this increment is an **unauthenticated,
unencrypted, application-level** transport. It does **not** implement or activate peer
authentication, an authenticated handshake, session key agreement/derivation, message encryption,
end-to-end encryption, cryptographic replay protection, forward secrecy, or key rotation. It adds
no cryptographic dependencies. No word in this ADR, the code, or the UI describes the new transport
or its ACK as *authenticated*, *secure*, *encrypted*, or *trusted*.

## 2. Actual message path — before and after

**Before (Increment 10):**
`ConversationDetailScreen → G2dMessageRepository.append → G2dKeystoreMessageStore` (local only).
No transport; a message never left the device.

**After (Increment 11):**
- Sender: `ConversationDetailScreen` → `G2dMessageDelivery.send(body)` →
  `G2dMessageRepository.append` (persist first, encrypted slot) → `G2dMessageEnvelopeCodec.encodeMessage`
  → `G2dMessageTransport.send` (frame type 40) → `G2cBleBridge.sendTestFrame` →
  `G2cBleManager` → `G2cGattLink` (MTU gate, fragmentation) → GATT write.
- Receiver: GATT write → `G2cGattServer` reassembly → native frame channel
  (`com.dumanmessenger/g2c/frames`) → `G2cFrameChannel` decode → `G2cBleMessageTransport.inboundEnvelopes`
  → `G2dMessageDelivery._onInbound` → `G2dMessageEnvelopeCodec.decode` →
  `G2dMessageRepository.receiveRemote` (persist-before-ack) → `G2dMessageEnvelopeCodec.encodeAck` →
  `G2dMessageTransport.send` (ack frame, type 40).
- Ack back: same inbound path → `G2dMessageDelivery._handleAck` →
  `G2dMessageRepository.markDelivery(receivedRemotelyUnverified)`.

The delivery service is the **only** new driver of persistence for transport reasons; it never
bypasses `G2dMessageRepository` or the encrypted store, and it never mints a second logical message.

Wiring: `main.dart` creates a dedicated `G2cBleMessageTransport(G2cBleBridge())` (separate from the
diagnostic screen's own bridge, so the diagnostic path is unaffected) and passes it to `DumanMessengerApp`.
`app.dart` builds a per-conversation `G2dMessageDelivery` inside `_ConversationDeliveryScope`, whose
lifetime equals the open conversation screen: created on open, `reset()` on a link-down transition,
disposed on close. When no transport/repository/conversation id is available the screen stays
local-only (the honest default, and every pre-existing test path).

## 3. Application envelope format (version 1)

Carried as the payload of one G2-C frame of type **40** (`g2dAppFrameType`). Big-endian:

```text
byte 0        version (= 1)
byte 1        kind    (= 1 message, 2 ack)
byte 2        messageId length L (1..64)
next L bytes  messageId (UTF-8, ^[a-z0-9]+$)
byte          conversationId length M (1..64)
next M bytes  conversationId (UTF-8, ^[a-z0-9]+$)
[message only] 2 bytes body byte-length B (big-endian, >= 1)
[message only] B bytes UTF-8 body (non-empty, no surrounding whitespace)
```

An ack ends after the conversation id (no trailing bytes). The whole envelope must fit one frame
payload (`<= 512`, mirroring `G2cGattProtocol.MAX_PAYLOAD_BYTES`). With two maximum-length ids the
fixed overhead is 6 bytes, so the maximum body is `512 - 6 - 2*64 = 378` UTF-8 bytes; with short ids
a larger body up to the 512-byte frame bound fits. `messageId` is the **existing stable logical id**
(`Random.secure()` 32-hex from Increment 10) — the codec never mints an id, so a retry re-sends the
same id. The envelope carries no key, fingerprint, device address, or identity secret by construction.

**Wire compatibility:** frame type 40 is distinct from the diagnostic type 1. The native transport
fragments/reassembles any payload up to 512 regardless of type, and `sendTestFrame` still validates
`type 1..255` and `payload <= 512`. No MTU, fragmentation, generation, or frame-header behaviour is
changed; the existing diagnostic exchange is untouched.

**Rejection behaviour (strict decode):** empty/oversized envelope, unsupported version, unknown kind,
truncated fields, trailing bytes, invalid id characters, invalid UTF-8, or an oversized body all throw
`FormatException`. Malformed/unsupported inbound envelopes are dropped — never inserted, never
acknowledged.

## 4. Delivery state semantics

`G2dDeliveryStatus` (transport metadata, **excluded** from `G2dMessage` logical identity so a retry
that only advances the status is still the same message):

- `none` — no transport submission attempted. Every message stored before this feature, and every
  inbound message, is `none`.
- `pendingTransport` — persisted locally and queued/submitted; the local transport has not yet
  accepted it.
- `transportAccepted` — the local GATT write/notification was accepted and queued. **NOT delivery.**
  Says nothing about the peer.
- `receivedRemotelyUnverified` — the remote application returned an application-level ack for this
  exact message id. The ack is **UNAUTHENTICATED**: it indicates a peer implementation following this
  protocol processed the message; nothing about the peer's identity; no resistance to a malicious
  active peer.
- `failed` — submission failed or was abandoned after a bounded retry.

There is **no** `read` state and none may be inferred from receipt or persistence. `transportAccepted`
is never labelled "delivered"; `receivedRemotelyUnverified` is never labelled authenticated/trusted.

UI labels (per message, honest): local persistence complete; whether transport submission was
accepted; whether an application-level ack was received; and an explicit "(unverified — not
authenticated)" qualifier on the ack label. No decorative checkmarks implying stronger guarantees.

## 5. ACK semantics and deduplication

Receiver (`G2dMessageDelivery._onInbound`, persist-before-ack):
1. Strict-decode the envelope.
2. Structurally validate ids (codec enforces `^[a-z0-9]+$` and bounds).
3. `G2dMessageRepository.receiveRemote` keyed on the stable id:
   - unknown id → `stored` (new row);
   - same id + same conversation + same body → `duplicate` (no write, no second row);
   - same id + different content → `conflict` (original untouched, **no ack**).
4. Acknowledge **only after** a successful persist/duplicate (a storage failure sends no ack).
5. A failed ack send is harmless: the sender's bounded retry re-delivers the same id, which the
   receiver dedups to `duplicate` and acknowledges again — so a lost ack never causes a second insert.

Sender (`_handleAck`): correlates an ack to the pending record by message id; ignores unrelated,
already-resolved, or stale-generation acks; advances only the matching message to
`receivedRemotelyUnverified`.

## 6. Retry behaviour and bounds

- Bounded: at most `maxSendAttempts` (default 3) attempts, `retryDelay` (default 2 s) between, and an
  `ackTimeout` (default 20 s) awaiting the ack. No indefinite retry, no automatic reconnect.
- Not-ready / busy / unavailable / disconnected / failed outcomes reschedule up to the bound, then
  mark `failed` (message stays locally persisted).
- A body too large for one frame, or an over-full pending set (`maxPending`, default 32), is kept
  locally and marked `failed` without submission — never silently dropped.
- `retry(messageId)` re-sends under the original id and creates no new message.

## 7. Persistence ordering

- **Persist-before-send:** `send()` calls `repository.append` (encrypted store) before any transport
  submission; a submission failure never deletes the message.
- **Persist-before-ack:** the receiver stores (or recognises a duplicate) before emitting an ack; a
  storage failure sends no ack.

## 8. Lifecycle, concurrency, and stale-callback handling

- The delivery is a `ChangeNotifier` scoped to one open conversation; `dispose()` cancels every
  attempt/ack timer and the inbound subscription, so timers cannot outlive the owning conversation.
- **Generation isolation:** every async callback/timer is tagged with a connection `_generation`.
  `reset()` (called on a link-down transition from `G2dMessageTransport.linkUp`, and available for a
  manual reconnect) increments the generation and clears the pending set, so a stale callback/ack for
  a prior link can never advance a newer session's message.
- All repository writes go through the single serialized `_serialize` point; the pending set is
  bounded (`maxPending`). No unbounded in-memory collections.
- The underlying native transport keeps the Increment 8/9 guarantees intact: client monitor sync +
  MTU gate + `writeOwner` attribution; server monitor sync + generation tokens. This increment does
  not modify them.

## 9. Compatibility and migration

- New persisted field `deliveryStatus` is **always written** and read back as `none` when absent, so
  records written before this feature decode unchanged. `formatVersion` is **not** bumped and there is
  **no migration**; existing conversations/messages remain intact.
- An unknown *present* `deliveryStatus` value is rejected (strict decode), never silently repaired.
- Malformed/partial documents stay fail-closed (whole-document-or-nothing), unchanged.

## 10. Tests

**Dart (deterministic, device-free) — `test/message_transport_delivery_test.dart` (40):**
envelope round-trip, unsupported version, unknown kind, truncation, trailing bytes, empty/whitespace
body, malformed id, oversized body, invalid UTF-8, `toString` body-withholding; persist-before-send;
no-connection keeps message local; transport-acceptance vs remote-ack distinction; transport failure
preserves local message; retry preserves id and creates no duplicate; unrelated/duplicate ack;
reset invalidates a pending attempt (stale ack ignored); first delivery persists+acks; duplicate
same-content single insert + re-ack; conflicting same-id rejected + not acked; storage failure not
acked; malformed/oversized inbound dropped; out-of-order both persist once; ack-failure-after-persist
harmless; legacy record decodes as `none`; unknown status rejected; `toMap`/`fromMap` round-trip;
`markDelivery` unknown id throws; identity excludes delivery; and the production
`G2cBleMessageTransport` bridge (readiness, server-role readiness, outcome→result mapping, app frame
type, linkUp transitions).

**Native — `:app:compileDebugAndroidTestKotlin`** compiles the Increment 11 instrumented scenario;
`:app:testDebugUnitTest` 46 tests pass (unchanged suites).

**Not unit-testable on the JVM (stated):** real Binder-thread concurrency, actual radio/controller
behaviour, and the physical envelope fragmenting across a real link — validated by the single
two-device run below.

## 11. Physical two-device validation

Run via `scripts/validate-ble-two-device.ps1` on the established devices (central SM-G610F / API 27,
peripheral SM-G970F / API 31). The instrumented test now performs, **in addition to** the existing
type-1 diagnostic exchange (kept intact, `inbound=2`, `match=true` both directions):

- central → peripheral a **small** application envelope (type 40) → receiver persists → **ack** →
  sender `receivedRemotelyUnverified`;
- a **duplicate** delivery of the same id/content → receiver does **not** store twice yet still acks;
- a **larger** application envelope (506 bytes) that **fragments at every supported MTU** → receiver
  reassembles, persists, acks.

The native scenario uses a **Kotlin mirror** of the Dart envelope byte layout so the physical run
carries the exact production envelope format. Evidence and the honest split are recorded in the
final report: the run proves the transport carries real application envelopes with persist-before-ack
and dedup over real BLE; the Dart delivery service's full semantics are proven by the deterministic
unit tests. The runner's scope statement ("transport only; not authentication, encryption or delivery
evidence") still bounds the conclusion.

**Run status (executed):** the single authorized two-device run completed as `20261215-035845`
(central SM-G610F / API 27, peripheral SM-G970F / API 31), **RESULT: PASS**, runner exit 0, both
instrumentations `OK (1 test)` with no assertion failure. Cert-aligned APKs (both signed
`63562b1c…83ad`) installed in place via `install -r`; app data / Keystore / identities untouched.
Observed over real BLE:
- MTU gate intact — `client_mtu_ready:mtu=247 fallback=false`; the first app write was issued at `mtu=247`.
- Small app envelope (26 B) sent (`app=small direction=out kind=message`), receiver `persisted=true
  dedup=false`, ack returned (`direction=in kind=ack`), sender advanced to `receivedRemotelyUnverified`.
- Duplicate same-id delivery → receiver `persisted=false dedup=true` yet still acked; the test asserts
  exactly two distinct stored messages (not three) — application dedup proven.
- Larger app envelope (506 B) fragmented across three writes (244/244/49), reassembled, `persisted=true`, acked.
- The existing type-1 diagnostic exchange is unaffected (`inbound=2`, `match=true` both directions); clean
  teardown (`late_frames=0`, no `advertising_failed_3`); `authenticated=false` throughout.
Scope remains transport-only: an application ack is an unauthenticated signal — not delivery, identity, or trust.

## 12. Explicitly unimplemented (design-only) security features

Peer authentication; authenticated handshake; session key agreement/derivation; message
encryption/decryption; end-to-end encryption; cryptographic replay protection / nonce protocol;
forward secrecy; cryptographic key rotation; identity or peer-binding format changes; any claim that
a valid peer binding authenticates the remote application or its ACK. These remain documented design
pointers in SECURITY-ARCHITECTURE.md / THREAT-MODEL.md and require separate authorization and a
security review before any of them is implemented.

## 13. Limitations

- The app-level ACK is an unauthenticated signal; it resists nothing against a malicious active peer.
- Inbound persistence currently runs while a conversation is open (the delivery is conversation-
  scoped); a background ingestion service is a future increment.
- A successful GATT write callback or `transportAccepted` is **not** delivery; only an application ack
  advances past that, and even then it is unverified.
- Android is the implemented/validated platform; iOS remains unimplemented and unvalidated.
- No radio/controller-level proof; full-fidelity HCI capture remains unavailable on these stock
  non-root devices (see the BTSnoop extraction report).
