# G2D-AUTH-SESSIONS-DESIGN — Implementation-Ready Authenticated-Session Design (Increment 12)

**Status: DESIGN ONLY — nothing here is implemented, activated, or a security claim.** Companion to
[ADR-G2D-AUTH-SESSIONS-READINESS.md](ADR-G2D-AUTH-SESSIONS-READINESS.md). No crypto dependency was added;
no identity/binding/trust/message/BLE behavior was changed. Every "MUST/should" below describes a *proposed*
future build that is blocked on owner approval + independent review. This document does not authorize
implementation.

It is grounded in the **actual current source** (verified 2026-12-15), not only the 2026-11 design docs, so
the authenticated layer is designed to coexist with the shipped Increment-11 messaging path.

---

## 1. Phase A — current-state (source-grounded), with the security distinctions made explicit

The app today establishes, and only the following (citations are real code):

- **Device identity:** software Ed25519 (signing) + separately generated X25519 (agreement), produced by
  `package:cryptography` and self-checked at generation. `identity_key_provider.dart:71-72,82-103,200-242`.
  Private seeds live in Dart memory at runtime; at rest they are sealed under a non-exportable Keystore
  AES-256-GCM key, alias `g2d.identity.keys.v1`, in the `identity_keys` slot — distinct from the record
  wrapper alias `g2d.identity.wrap.v1`. `identity_key_material.dart:19-25,53-86`, `identity_key_material_store.dart:74-76`,
  `MainActivity.kt:86-91`, `G2dIdentityKeyring.kt:57,362-384`.
- **Public-key binding:** a versioned signed self-binding `G2dKeyBinding` (domain `DumanKeyBinding/v1`,
  digest `DumanKeyBindingDigest/v1`, generation + predecessor-digest rotation chain). `key_binding.dart:126,130,159-175,334-374`.
- **Peer trust:** explicit human decision, states `unverified/bindingVerified/bindingInvalid/identityChanged/acceptedByUser`;
  the evaluator never auto-promotes to `acceptedByUser`. Persisted in the `peers` slot (`g2d.peers.v1`),
  storing **fingerprints, not keys**, and no trust beyond `state`. `binding_trust.dart:29-51,201-242,63-68`,
  `peer_binding_repository.dart:78-81,237-437`, `peer_binding_store.dart:27-51,173-219`.
- **BLE connection / Link Session:** transport lifecycle **only**; `authenticated` is hardwired false and the
  Dart decoder throws if native ever reports authenticated. `g2d_link_session.dart:60-62,111,136-147`,
  `g2c_ble_status.dart:301-304`. MTU gate, fragmentation, and client/server generation guards are intact.
  `MtuNegotiation.kt:80-111`, `G2cGattLink.kt:59-67`, `G2cGattServer.kt:71-77`.
- **Message envelope / delivery / ACK:** envelope v1 (frame type 40) is strict and **carries no identity/auth**;
  the ACK is an unauthenticated application signal (`receivedRemotelyUnverified`); persist-before-send,
  persist-before-ack, dedup on stable id, bounded retry, generation isolation. `g2d_message_envelope.dart:4-11,32-40`,
  `g2d_message_delivery.dart:11-18,77-114,201-227`, `message.dart:48-53`.

**The distinctions that must never be conflated (current reality):**

| Concept | Exists in code today? | What it actually proves |
|---|---|---|
| Device identity (Ed25519/X25519) | Yes | A keypair exists and is wrapped at rest |
| Public-key binding | Yes (v1) | The Ed25519 key vouched for the X25519 key at a generation — **not** a person, **not** currency (a replayed older binding verifies) |
| Peer trust | Yes (explicit) | A human tapped "accept" for a fingerprint |
| BLE connection | Yes | A GATT link with a peer device |
| Link Session | Yes | Transport lifecycle state; `authenticated=false` always |
| **Authenticated cryptographic session** | **NO** | — nothing authenticates a peer at the protocol layer |
| **Message integrity / authenticity** | **NO** | Envelope is unauthenticated; no MAC/signature over messages |
| **Message confidentiality (in transit)** | **NO** | Bodies are plaintext on the wire; only at-rest encryption exists |
| Application ACK | Yes | A peer app processed the id — unauthenticated |
| **Authenticated delivery receipt** | **NO** | — |

**Conversations are not associated with any peer.** `G2dConversation` carries no peer/key/route
(`conversation.dart:1-6,57-66`); messages key on a local `conversationId`, and the envelope carries
`messageId`+`conversationId` but no device id (`g2d_message_envelope.dart:21-24`). Any authenticated design
**must** introduce a conversation↔peer↔session association (owner decision; companion §5.3).

### 1.1 Over-claim / implication risks found in the current tree (fix-or-watch list)

The prose is disciplined, but these names/states/docs could imply more than the code proves. None were
changed this increment (design-only); each is a candidate for a follow-up hardening/labeling increment:

- **`trust_state.dart` is an unwired model** exposing `identityAuthenticated` / `sessionEstablished` /
  `hasAuthenticatedIdentity` (`trust_state.dart:38-39,144-185`) with a `G2dPeerTrustStore` referenced nowhere
  else. **Highest risk:** wiring the transport to it would imply a crypto session that does not exist. Recommend
  gating it behind an explicit "design model, not live" marker or removing until a session layer lands.
- **`G2cExplicitTrustStore`** (`G2cProtocol.kt:64-101`) is process-local, uses a **non-domain** raw-byte
  fingerprint (`G2cProtocol.kt:52-57`, ≠ the identity fingerprint), and its error text says "Trusted identity
  key replacement rejected" — a "trust store" name implying persisted trust it does not provide.
- **`authenticated`/`authenticating` enum values** and `G2cLinkSnapshot.isAuthenticated` (`G2cProtocol.kt:104-114`)
  exist but are never produced and are actively rejected — safe today, but a future reader could "set" them.
- **`isSecureAtRest` / `hardwareBound` / `wrapKeyHardwareBacked`** (`identity_store.dart:72`,
  `identity_models.dart:63`, `platform_key_capabilities.dart:147-148`) are accurate only when probe-gated;
  the bare words invite misquoting. Keep them strictly probe-derived.
- **Frame `counter` / `frameSequence`** are ordering only, "NOT replay protection" (`g2c_frame_channel.dart:46-48`,
  `G2cBleManager.kt:81-83`) — naming risk.
- **Doc-level (external) over-claims:** `ADR-G2-C-ANDROID-SECURE-BLE-LINK.md` filename/title "secure BLE link";
  `docs/02-technical-architecture.md` "E2EE (Noise_XX + Double Ratchet)" and `docs/04-security-privacy.md`
  "E2EE Without Servers" describe the **reference/TypeScript** vision, not the Flutter app (no such code). Keep
  the README counter-disclaimer ("It is **not** a secure messaging service") adjacent to these.
- **Stale under-claims (opposite direction):** `my_identity_screen.dart:20-21,445-446` and
  `identity_key_material.dart:48-51` still say "no signed binding exists / does not authenticate the X25519",
  but a v1 signed binding **is** created and stored (`identity_android_runtime.dart:237-239`). These should be
  corrected to "a v1 signed self-binding exists; it is not human verification" in a follow-up.

---

## 2. Phase B — threat model deltas (see [THREAT-MODEL.md](THREAT-MODEL.md) + G2-D §5 for the full register)

The existing register covers MITM, impersonation, replay, downgrade, injection, etc. This increment records
what the **current shipped code** changes or newly exposes, each with objective / mitigation-now / proposed /
residual / evidence:

| Threat | Objective | Existing mitigation (real code) | Proposed (design) | Residual risk | Required evidence |
|---|---|---|---|---|---|
| Active MITM at first contact | Peer identity is the intended one | **None at protocol layer.** Peer import verifies only the self-signature; the fingerprint is self-derived from the presented key, so an attacker-chosen Ed25519 key imports as a valid "new peer" (`peer_binding_repository.dart:254-308`) | X3DH + identity-key comparison + out-of-band fingerprint/QR ceremony (G2-D-TRUST-AND-VERIFICATION §3) | Until the ceremony is done, a substituted bundle yields a normal-looking "new peer" | Handshake KAT + a two-device MITM-substitution test proving "identity changed", not silent trust |
| Message confidentiality | Peers (not relays/eavesdroppers) read bodies | **None in transit.** Bodies are plaintext in envelope v1; only at-rest AES-GCM | E2E provider (libsignal Double Ratchet) encrypts each message | Radio eavesdropper reads plaintext until E2E lands | Two-device: ciphertext on wire ≠ plaintext; receiver decrypts |
| Message integrity / injection | No forged/altered messages accepted | Envelope is structurally strict but **unauthenticated** (`g2d_message_envelope.dart:4-11`) | Provider AEAD + session binding; reject on auth-fail before state mutation | Unauthenticated until E2E | Tamper/replay tests; wrong-key rejection |
| Replay / duplicate | A message processed once | **Application dedup on stable id** (`receiveRemote` stored/duplicate/conflict) — reliability only, not cryptographic replay defense (`message_repository.dart:162-179`) | Provider ratchet/counter replay state + DMP §8 dedup cache | App-level dedup does not stop cross-session replay | Nonce/counter uniqueness + out-of-order tests |
| Conflicting-id substitution | Same id, different content rejected | **Yes, structurally**: conflict → no overwrite, no ack (`g2d_message_delivery.dart:216-219`) | Keep, plus provider-authenticated sender id | — | Conflict test |
| Session confusion across reconnects | A stale callback can't advance a newer session | **Yes:** delivery `_generation` + native client/server generation + `writeOwner` (`g2d_message_delivery.dart:131-183,244-251`, `G2cGattLink.kt`, `G2cGattServer.kt`) | Bind the session/ratchet to a session id + generation; never resume across a peer-identity change | Reconnect semantics of the provider must be constrained, not assumed | Stale-callback-after-reconnect tests (local + two-device) |
| Downgrade | No silent fall back to plaintext | Envelope v1 is the only mode today (nothing to downgrade *from*) | v2 must reject v1-as-verified and unknown versions (DMP §4.2, §10) | A dual-mode transition window is the risk | Version-negotiation + downgrade-attempt tests |
| Resource exhaustion / oversized | No unbounded allocations | Envelope ≤512, fragmentation ≤2048/≤192, `maxPending` 32, bounded retry (`g2d_message_envelope.dart:40`, `G2cFragmentation.kt:8-10`, `g2d_message_delivery.dart:40`) | Keep hard caps; add DMP §6 policy constants as reviewed values | Caps must be enforced before allocation | Fuzz + oversized/malformed tests |
| Termination mid-persist / mid-handshake | No torn state | Storage is temp+fsync+rename, whole-doc-or-nothing (`G2dIdentityStorage.kt:180-189`) | Atomic commit of ratchet/replay/inbox **before** ack (DMP §8/§9) | Crash windows in the new state machine | Interrupted-write + crash-during-handshake tests |
| Keystore loss / invalidation | Detect, fail closed | Missing-key `KEY_MISSING`, no silent re-key (instrumented `G2dIdentityKeystoreInstrumentedTest.kt`) | Define session-store behavior on key loss (wipe + re-handshake) | Device backup/restore asymmetry | Key-invalidation tests |
| Metadata leakage | — | Not addressed (out of scope) | Note: packet id is repeated in clear for dedup (DMP §1) — a correlation risk | Real | Documented, not mitigated in v1 |

Cryptography can address: confidentiality, integrity, peer authentication, replay, downgrade, FS/PCS.
It **cannot** address (needs device ops / UI / policy): endpoint compromise, the human verification ceremony,
metadata/radio exposure, DoS resource limits, backup/restore, and the correctness of *composition*.

---

## 3. Phase E — proposed target architecture (design, mapped to real files)

### 3.1 Identity layer (E.1)
Reuse the **Ed25519 identity key** as the protocol identity root (import into libsignal `IdentityKey`);
adopt **libsignal-managed SPK/OPK** for X3DH; keep the existing v1 self-binding as the app-level device
binding (or migrate to DMP §3 COSE_Sign1 v2 under review). Do **not** feed the separately-generated X25519
as a Signal SPK without a reviewed mapping (ADR §5). No identity regeneration, no binding-format change now.

### 3.2 Handshake & authentication (E.2)
- Roles: the device that opens/has the link initiates; both are present at first contact (BLE), so an
  interactive X3DH bundle exchange is affordable **in band** after `service_ready` (G2-D ADR §7), before any
  message is accepted.
- Identity proof: X3DH binds each side's long-term identity key into the session; the app compares the
  derived identity fingerprint against the pinned value; mismatch → terminal "identity changed".
- Key agreement + confirmation + transcript binding: provided by X3DH + the first Double Ratchet messages;
  the app must verify the remote identity static equals the signed binding (DMP §4.1) and must **not**
  downgrade to a bare-key session on mismatch.
- Version negotiation / downgrade: single profile/suite in v1; unknown version/suite rejected; no fallback to
  envelope v1 as "verified" (DMP §4.2).
- Failure/timeout/simultaneous-initiation/reconnect: bounded handshake timeout; simultaneous-open handled by
  libsignal session ordering; **no automatic reconnect** (matches current lifecycle — `g2d_link_session.dart:243-262`).

### 3.3 Session lifecycle (E.3)
- Session id derived from (local device id, peer device id, session generation); stored per peer.
- Key hierarchy: root → chain (send/recv) → per-message keys, per Double Ratchet; counters/nonces owned by the
  provider, never hand-rolled (DMP §6.3).
- Duplicate/out-of-order: provider skip-buffer handling, bounded.
- Persistence: a **new Keystore-wrapped slot** (same six-slot rules: AES-256-GCM, fresh IV, generation-bound
  AAD, alternating, temp+rename) holding ratchet/session state; atomic commit before ack.
- Invalidation / restart recovery: recover durable session state on restart; invalidate on identity change or
  key loss; **v1 refuses cross-reconnect resumption** unless the provider's own session semantics are reviewed
  and constrained (G2-D §12 row 7).
- Peer revocation: fail closed; never auto-merge (G2-D-TRUST-AND-VERIFICATION §4/§5).

### 3.4 Message protection (E.4)
- AEAD + integrity + FS/PCS via the provider (Double Ratchet); provider ciphertext is opaque to the transport.
- AAD / context: bind conversation + peer context inside the authenticated payload (DMP §5.1 fields), sender
  device id checked against the authenticated peer; **no** per-message Ed25519 / non-repudiation claim.
- Message ids: reuse the stable logical id; the provider owns its own message counter.
- Max size / fragmentation: ciphertext grows over plaintext; must fit the 512-byte frame / 2048-byte message
  budget or the app must fragment at the **application** layer with reviewed caps (companion §6).
- Failure: auth-fail before any state mutation, no crash, no secret leak (DMP §9).

### 3.5 Delivery & ACK protection (E.5) — keep these distinct
1. **Transport write completion** — `client_write_return:ret=true` / `server_notify_call:accepted=true` (today).
2. **Remote application persistence** — receiver stored the message (today's `persisted=true`).
3. **Cryptographically authenticated receipt** — an ACK produced inside the E2E session, bound to the
   message id + session; only this may be shown as "confirmed" (design; DMP §8 recipient ACK).
4. **Read receipt** — **not implemented and not inferred** anywhere (task §181; DMP §8 has no read status).
The current `receivedRemotelyUnverified` must **not** be relabelled as (3) until a real authenticated receipt
exists; the transition is a versioned change (companion §6).

### 3.6 UI states (E.6) — labels gated on proof
Allowed only when the corresponding proof exists: `identity verified` (after out-of-band comparison),
`session establishing`, `session authenticated` (after handshake + static-key match), `message encrypted`
(after provider seals), `receipt authenticated` (after an E2E ACK). **Never** shown before proof: any
"secure/encrypted/verified/authenticated/trusted" label while the transport is envelope v1 (plaintext,
unauthenticated). Keep the honest current labels ("unverified — not authenticated") until E2E actually lands.

---

## 4. Phase F — wire format coexistence + migration (design; no change now)

- **Never reinterpret Increment-11 envelope v1 / frame type 40 as encrypted.** v1 stays v1 (plaintext,
  unauthenticated, `receivedRemotelyUnverified` semantics unchanged).
- Proposed **additive** scheme (choose one at D1, both preserve v1):
  - **Option W-a (new frame types):** reserve distinct BLE frame types for handshake/control and for E2E
    messages (e.g., 41 = session control, 42 = E2E message), leaving 40 = legacy plaintext app envelope. The
    envelope `version` byte then also carries the profile. Clean separation; no ambiguity.
  - **Option W-b (envelope version 2):** bump the envelope `version` from 1 to 2 with new kinds (handshake,
    e2e-message, authenticated-ack); a v2 receiver rejects v1 as unverified and vice-versa where required.
  - Either way, CBOR/COSE determinism and hard caps follow DMP §2; a v2-only path rejects v1/unversioned as
    **unsupported for verified messaging** (DMP §10).
- **Migration (non-destructive, mandatory):**
  - Preserve existing identity material, peer bindings, explicit trust decisions, conversations, messages, and
    delivery history. No destructive rewrite; no silent re-key.
  - Existing plaintext messages remain stored and readable, permanently labeled as pre-E2E/unverified.
  - New authenticated sessions begin fresh; a peer upgrades by performing the verification ceremony once.
  - A legacy reader, if ever authorized, is isolated and visibly "legacy/unbound", never auto-promoted to
    "verified" (DMP §10).
  - A versioned, reviewed migration + rollback plan is a gate (D1/§6), not an implementation step.

## 5. Phase G — security verification plan (strategy; no crypto tests run — nothing to run against)

**Local / automatable (once an implementation exists):**
- Known-answer tests for the provider (libsignal ships vectors) + X3DH/DR property vectors; Ed25519/X25519 via
  RFC 8032/7748 vectors.
- Handshake success/failure; mutual identity verification; **wrong-key rejection**; transcript modification;
  downgrade attempts; replay; duplicate + reordered messages; nonce/counter uniqueness; key separation;
  cross-session isolation; old-callback rejection (reuse the existing generation-isolation test harness);
  malformed/oversized frames; fuzz + property-based parsing (extend the existing strict-decode tests).
- Persistence corruption + interrupted-write (reuse `G2dIdentityStorage` test patterns); key loss/invalidation.
- Wire-format determinism for the chosen v2 scheme (mirror the DMP §2 deterministic-CBOR rules).

**Requires two physical devices (API 27 + API 31), via `scripts/validate-ble-two-device.ps1` + instrumented tests:**
- Real BLE handshake over the MTU gate + fragmentation; E2E ciphertext on the wire ≠ plaintext; receiver
  decrypts + persist-before-ack; authenticated receipt advances the sender state; reconnect/session-confusion
  isolation; peer rotation/revocation UX.

**Evidence required before ever claiming "end-to-end encrypted":** independent cryptographic review of the
*composition* (bundle exchange over BLE, trust ceremony, storage, replay handling), passing KATs + the
two-device suite on both platforms, pinned dependency provenance, and a signed review gate (G2-D D4/D6/D7).
None of that exists now, so the claim is prohibited.

## 6. Phase H — bounded implementation increments (proposed; each needs approval)

1. **H-0 (inert, no crypto):** correct the over-claim/under-claim labels in §1.1 (e.g., mark `trust_state.dart`
   as a design model; fix the stale "no binding exists" UI text). No behavior change; reviewable alone.
2. **H-1:** session store slot + provider-agnostic interfaces (no libsignal yet) + KAT scaffolding.
3. **H-2:** libsignal spike behind gates D2-a/D2-b/D2-c (owner builds; API 27 JNI probe).
4. **H-3:** in-band bundle exchange + X3DH session establishment over G2-C (design frozen first, D1).
5. **H-4:** Double Ratchet message protection + v2 wire coexistence (W-a/W-b).
6. **H-5:** authenticated receipt (E2E ACK) distinct from the current unauthenticated ACK.
7. **H-6:** verification ceremony UX + identity-changed/revocation flows.
8. **H-7:** two-device + cross-platform validation + independent review gate.
No increment activates crypto before its predecessor is reviewed.

## 7. iOS / cross-platform consequences (task §105)
Android is implemented/validated; iOS is unimplemented and there is no Mac/Xcode here. libsignal's shared
Rust core ships a Swift package, so the *protocol* can be identical on iOS later — but the current
Keystore-based storage, MethodChannel bridge, and G2-C BLE code are Android-specific. Any design here MUST be
expressed at a platform-neutral interface (session store, crypto provider, transport) so iOS is a port, not a
fork; the iOS key-storage equivalence (Secure Enclave vs Keystore) and the "unsupported third-party use"
libsignal risk apply on both platforms and must be re-validated per platform (never assume).

## 8. Non-goals / stop
This increment produces design + readiness documents only. It does not implement, activate, test, or
dependency-add any cryptographic protocol, and it changes no message/BLE/identity/persistence behavior. The
implementation stop remains active until the owner approves §7 of the ADR and an independent review is done.
