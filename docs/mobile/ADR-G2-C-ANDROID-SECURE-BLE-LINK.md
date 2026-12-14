# ADR: G2-C Android test-only secure BLE link

- **Status:** Transport architecture accepted for TEST-ONLY use. Owner-reported validation is recorded in the [G2-C acceptance record](G2-C-ACCEPTANCE-CHECKLIST.md): `flutter analyze` passed, `flutter test` 67/67 passed, the debug APK built, and the BLE workflow works on the owner's two physical phones. Authenticated protocol selection remains BLOCKED pending owner/security review and API-27 identity-key evidence, and **no independent security review has occurred**. No secure session is implemented.
- **Date:** 2026-11-09
- **Scope:** Android-only, TEST-ONLY G2-C link foundation. This ADR does not authorize production messaging integration.
- **Validation record:** [G2-C-ACCEPTANCE-CHECKLIST.md](G2-C-ACCEPTANCE-CHECKLIST.md) (evidence classes, gate ledger, known limitations). **Security work:** [G2-D-SECURITY-ARCHITECTURE-PLAN.md](G2-D-SECURITY-ARCHITECTURE-PLAN.md).

## Context and inspected boundaries

The post-PR-4 app already has API-version-aware Android permission reporting and foreground UUID-filtered BLE discovery/advertising in G2-B. Discovery results deliberately contain temporary session IDs and do not expose device addresses. The Flutter app has separate G2-A diagnostic and G2-B discovery channels. Android crypto in `mobile/app` has no existing mobile identity/session implementation. The repository's `src/crypto` is TypeScript simulator/browser code and is not a suitable native security dependency. The Flutter pubspec has no crypto or BLE dependency. No Android authenticated-handshake library is currently declared or pinned.

## Decisions

### BLE topology and lifecycle

G2-C supports both explicit Android GATT roles: the central/client scans and connects, and the peripheral/server registers the service and advertises. A deployment can choose either role on a given phone; simultaneous client+server role in one manager is rejected to bound concurrent resources. Discovery is an explicit, foreground-only UUID-filtered scan with a 20-second timeout and at most 32 opaque random candidate tokens. The token is not identity; native code retains the device reference only in memory and does not emit its address or name. Connect consumes a selected token (unknown/stale token fails closed). The server starts advertising only after an explicit `startServer`, and the whole G2-C scan/link/server is stopped on Activity pause or bridge disposal.

G2-C primary service UUID: `a71c0001-7d2b-4f5a-9d11-6c47c20a0001`; bidirectional data characteristic UUID: `a71c0002-7d2b-4f5a-9d11-6c47c20a0001`; Client Characteristic Configuration Descriptor is the standard `0x2902`. The characteristic uses write-with-response and notify. Notifications require CCCD subscription; client considers the service ready only after descriptor write completion, server only after valid CCCD subscription. Server accepts one peer at a time and rejects other concurrent peers; teardown clears GATT/server/advertiser references and pending buffers. UUID matching is transport routing only, never identity proof.

MTU starts at mandatory ATT default 23. The client requests 247 after notification setup; the first outbound write is now gated on that negotiation resolving (see *MTU write gate, callback threading, and advertising teardown* below) rather than issued at an unknown MTU. Both sides use the negotiated MTU when known and reserve the ATT 3-byte operation overhead. Application fragmentation has a 9-byte fragment header, 2,048-byte maximum reassembled message, at most 192 fragments, one in-flight message per direction, strictly ordered zero-based fragments, full declared-length checks, and a 15-second reassembly deadline. At default ATT MTU 23 this leaves 11 fragment payload bytes and 187 fragments for the maximum message, within the cap. G2-C frame validation has a 4-byte header and at most 512-byte frame payload (516-byte full frame). These limits bound buffers; fragmentation/reassembly is still unauthenticated and never proves peer identity.

All BLE work is user/foreground initiated. Client connection uses `connectGatt(context, false, callback, TRANSPORT_LE)`, available at API 27; server open/service/advertise and scan APIs also predate API 27. Android 12+ checks CONNECT, SCAN, and ADVERTISE runtime grants separately. API 23–30 scan checks legacy ACCESS_FINE_LOCATION; below API 23 runtime grants do not exist. No API 33-only write/notification overload is required. Connection, service registration/discovery, descriptor setup, scan, and assembly have bounded deadlines; disconnect, permission loss, Activity pause, timeout, malformed data, or write failure clear local operations. No background scan/service is introduced.

### MTU write gate, callback threading, and advertising teardown (Phase 2 hardening)

**MTU write gate.** A first outbound write issued while an ATT MTU change is still in flight (the
`requestMtu(247)` was accepted but `onMtuChanged` had not yet been delivered) was observed, across
three two-device runs, to be silently dropped by the local stack: `writeCharacteristic` returned
true, `onCharacteristicWrite` never fired, and the peer application received nothing until the
15-second transport timeout tore the link down. Deferring the first write until the negotiation
resolves removed the failure on the experimental build (a later run reached a full bidirectional
exchange). The finalized gate is a pure, unit-tested decision model (`MtuNegotiation.kt`) driven by
`G2cGattLink`:

- `requestMtu` **accepted** → gate `Negotiating`; the first `sendFrame` frame is held as a single
  pending operation (never fragmented or written at the default) and released exactly once when
  `onMtuChanged` reports success, fragmenting at the negotiated MTU.
- `requestMtu` **synchronously rejected** (never dispatched, so no MTU transition is in flight) →
  safe fallback to the ATT default 23, logged distinctly (`client_mtu_ready … fallback=true`).
- `onMtuChanged` **failure status**, an **invalid MTU (< 23)**, or the **10-second negotiation
  deadline** → a bounded fail with a distinct code (`mtu_negotiation_failed` / `mtu_negotiation_timeout`);
  an accepted-but-unresolved negotiation never falls back to a 23-byte write mid-transition.
- Negotiated MTU is clamped to the fragmentation ceiling (≤ 517); a smaller-than-requested MTU ≥ 23
  is used as-is.

The negotiation deadline uses a timer independent of the transport-write timer, is cancelled on every
exit from `Negotiating` (success, fallback, or failure), and is cleared on `connect`/`close`/`fail`/
`disconnectFromRemote`, so exactly one MTU timer is live per connection and none can release a frame
or fail a link after teardown. `connect()` is the sole reset of the gate and the retained message id.

**Callback threading and synchronization.** The client uses
`connectGatt(context, false, callback, TRANSPORT_LE)`. Verified against the AOSP framework source for
both the API-27 and API-31 lines, that overload passes **no `Handler`**, and the documented contract
is that callbacks are then delivered on **"an un-specified background thread"** — not the main looper.
Because the Binder thread pool can dispatch concurrently, an earlier assumption of main-thread
confinement was unsound: the `@Synchronized` mutators run on caller threads (platform-channel /
instrumentation) while the callbacks previously read shared, non-volatile GATT/MTU/outbound/gate
state with no lock and no happens-before edge. The fix makes the synchronization discipline uniform:
every `BluetoothGattCallback` method and every timeout runnable now acquires the same object monitor
as the `@Synchronized` mutators, and `fail()` / `disconnectFromRemote()` are `@Synchronized`. All
shared state is therefore read and written under one lock, giving mutual exclusion between concurrent
callbacks and caller threads plus memory visibility. This changes no BLE timing, write type, MTU
request, fragmentation, UUIDs, channel contracts, or payload-withholding behavior.

**Advertising teardown correction.** The peripheral's `AdvertiseCallback.onStartFailure` treated
`ADVERTISE_FAILED_ALREADY_STARTED` (code 3) as benign only while the server was still running. A
post-disconnect re-advertise (`resetPeer` → `startAdvertising`) that raced with `stop()` delivering
that code after `server` was already nulled fell through to `fail("advertising_failed_3")`, producing
a misleading `server_failure` token after an otherwise successful exchange. The classification is now a
pure, unit-tested predicate (`AdvertiseFailure.kt`): `ADVERTISE_FAILED_ALREADY_STARTED` is benign
regardless of server state (it only means the same advertiser callback is still registered), while
every other error code still fails the server. Genuine advertising failures are not suppressed.

**Scope and limits.** These are transport-layer changes to the TEST-ONLY G2-C link. They establish no
authentication, encryption, replay protection, session keys, or peer identity, and `authenticated`
remains false throughout. The MTU-race is a **supported** cause of the observed app-boundary failure
signature, not a proven sole root cause of every transport failure; the radio/controller interior
remains unobservable on these stock non-root devices (see the BTSnoop extraction and HCI feasibility
records). The finalized gate is validated by `:app:compileDebugKotlin` and JVM unit tests only; the
earlier passing two-device run exercised the experimental gate, not this finalized build, so a separate
physical two-device validation of the finalized build is still required.

### Server callback threading and generation safety (Increment 8)

**Server/advertiser callback threading.** `BluetoothManager.openGattServer(context, callback)` does
**not** confine `BluetoothGattServerCallback` delivery to the main looper. Verified against the AOSP
`BluetoothGattServer` for API 27: its `IBluetoothGattServerCallback.Stub` invokes `mCallback.onX(...)`
directly on the incoming Binder thread (no `CallbackDelegate`/`Handler` wrapper), and the API 31
mainline module behaves the same way. The Binder thread pool means server callbacks can arrive
**concurrently on different threads**, and `start`/`stop`/`sendFrame`/`revalidate` run on the caller
(platform-channel / instrumentation) thread. The earlier client-side conclusion therefore applies
*more* strongly to the server: main-thread confinement cannot be assumed.

**Synchronization strategy.** The server now guards all shared mutable state (`server`, `advertiser`,
`advertiseCallback`, `peer`, `mtu`, `subscribed`, `serviceReady`, `outbound`, `outboundIndex`,
`pendingNotificationIndex`, `serviceAdded`, `nextMessageId`, `destroyed`, `timeout`, and the
`reassembler`) under a single monitor: every `BluetoothGattServerCallback` method, every
`AdvertiseCallback` method, and both timeout runnables run inside `synchronized(this@G2cGattServer)`,
and `fail`/`resetPeer`/`startAdvertising`/`notifyNext`/`respond`/`abortOutbound`/`armTimeout`/
`armTransportTimeout`/`cancelTimeout`/`onDestroy` are `@Synchronized`. `start`/`stop`/`sendFrame`/
`revalidate` were already `@Synchronized`. All access is therefore under one lock, giving mutual
exclusion between concurrent Binder-thread callbacks and caller threads plus memory visibility. The
Binder calls made while holding the monitor (`addService`, `notifyCharacteristicChanged`, `respond`,
`cancelConnection`, `stopAdvertising`, `close`) are asynchronous and never re-enter a server callback
synchronously, so there is no lock-order inversion or self-deadlock.

**Generation token (the server-specific piece).** Unlike the client, which rejects stale callbacks by
comparing the `gatt` instance it was registered for, the server callbacks receive only the peer
`device`, never the server/advertiser instance — so a single reused callback object cannot tell a
current callback from one belonging to a prior `start()`. The server therefore carries a `@Volatile`
`generation` counter, bumped on every `start()` and `stop()`, and creates a **fresh** server callback
and advertiser callback per generation that capture their `generation` and drop themselves via
`isCurrentGeneration(gen, generation)` when it no longer matches. This makes a late callback or timer
from a stopped server provably inert across a rapid `stop()`→`start()` cycle, which the old
`server == null` guard alone could not (a stale callback arriving after a restart saw a non-null new
`server` and could mutate the new connection). The peer-admission and notification-completion ordering
rules were extracted into a pure, unit-tested model (`ServerBleDecisions.kt`) reused by the callbacks.

**Advertising teardown.** The `AdvertiseCallback` benign-classification from the prior increment
(`AdvertiseFailure.kt`) is retained and now also generation-guarded, so a post-disconnect re-advertise
that races with `stop()` neither surfaces a misleading `server_failure:advertising_failed_3` nor acts
on a newer generation.

**Client/server integration preserved.** These are server-side changes only; the client MTU write gate,
monitor-based callback synchronization, I‑1/I‑1a/I‑1b diagnostics, frame encoding/fragmentation/
reassembly, and the MethodChannel/EventChannel contracts are unchanged. Client and server still agree
on readiness semantics (`CONNECTED_UNAUTHENTICATED` → `SERVICE_READY`) and MTU (request 247, accept
≥ 23, clamp ≤ 517). This is transport hardening: authentication remains explicitly false and no
handshake, session key, replay protection, or encryption is introduced.

**Testing.** `ServerBleDecisionsTest` (13 JVM tests) covers generation staleness, peer-admission
ordering, and notification-completion dispatch (including the stale ladder and its precedence). The
concurrency guarantees themselves are structural (one monitor over all shared state) and cannot be
exercised by JVM unit tests — `G2cGattServer` constructs a main-looper `Handler` and so cannot be
instantiated without Robolectric or a device; they are validated by code audit, compilation, and the
physical two-device run. Hardware-only behaviors (real Binder-thread delivery, radio/controller
delivery, actual advertising start/stop timing) are explicitly not covered by unit tests.

### Client connection-generation ownership and late-callback correlation (Increment 9)

**Connection-generation ownership (client).** The client already rejected stale GATT callbacks by
comparing the callback's `gatt` argument to the instance it currently owns (`this.gatt !== gatt`) in
every `BluetoothGattCallback` method, and `connect()` allocates a fresh `BluetoothGatt` per attempt.
That identity check is the client's per-connection callback ownership and is sufficient to prevent an
old connection's callback from **mutating** a newer connection's state — verified across disconnect
before/at/after SERVICE_READY, during MTU negotiation, during a fragmented write, and across repeated
connect/close cycles (each `connect()` resets `closed`, the MTU gate, `mtuPending`, both timers, the
reassembler, and the outbound queue). No automatic reconnect is introduced; lifecycle ownership stays
deterministic and caller-driven.

**Stale-timeout isolation.** The MTU-negotiation timer was already generation/instance-guarded. The
transport and setup deadline (`armTimeout`) now additionally captures the owning `gatt` at arm time and
no-ops if the connection instance has since changed, so a Handler task dispatched for an earlier
connection can never fail a newer one (belt-and-suspenders on top of `cancelTimeout()` at every
terminal transition).

**Message-correlation fix (the confirmed defect).** The I‑1a design retained `outboundMessageId` across
queue retirement so a late callback on the *same* connection still reported its operation id. But
after a **reconnect**, a late callback from the previous connection was correctly *rejected*
(`not_our_gatt`) while its diagnostic still printed the **new** connection's retained id — a false
attribution. The fix ties the id to its owning connection instance: a new `writeOwner` field records
which `BluetoothGatt` the last-attempted operation belongs to (set in `sendFrame`/`releasePendingForMtu`,
cleared only in `connect()`), and every write-path event renders `msg` via the pure
`attributeWriteMessageId(callbackIsOwner, ownerPresent, messageId)`: the real id when the callback's
`gatt` is the owner, `none` before any operation on the connection, and `stale` for a non-owner
callback. `onCharacteristicWrite` entry/stale/error/ok, the write call/return, and the timeout event
all pass the callback's `gatt`. This prevents incorrect message attribution without inventing an
operation token Android does not return.

**Residual limitation (documented, not eliminated).** Android's `onCharacteristicWrite` carries no
application-defined write token — only the `BluetoothGatt` instance and characteristic. Correlation is
therefore **exact within one connection** (single-in-flight means at most one operation owns the id at
a time) and **connection-scoped across reconnects** (a callback from a prior `gatt` is now marked
`stale` rather than mis-attributed). A hypothetical duplicate/late callback for an *earlier* operation
on the *same still-active* `gatt` cannot be distinguished from the current one and would report the
current id; this is not reachable under the single-in-flight + terminal-state model but is stated as
the irreducible platform limit. No claim is made that a callback can always be tied to a specific
write beyond its connection.

**Preserved.** I‑1/I‑1a/I‑1b diagnostics, frame encoding/fragmentation/reassembly, MTU gate and default
23 fallback, `WRITE_TYPE_DEFAULT`, single-in-flight, MethodChannel/EventChannel contracts, payload
withholding, and explicit unauthenticated status are unchanged. The `msg` field gains one additional
rendered value (`stale`); Dart validates diagnostic `detail` by length only, so no decoding contract
changed.

### Permission request policy (implemented in TEST-ONLY bridge)

The Android app manifest already declares optional BLE hardware, legacy BLUETOOTH/BLUETOOTH_ADMIN capped at API 30, ACCESS_FINE_LOCATION capped at API 30, and Android 12+ BLUETOOTH_SCAN with `neverForLocation`, BLUETOOTH_CONNECT, and BLUETOOTH_ADVERTISE. App Gradle delegates both `targetSdk` and `minSdk` to Flutter (`flutter.targetSdkVersion` / `flutter.minSdkVersion`); this repository does not pin their resolved numeric values, so release/device validation must record them.

G2-C requests only per-operation runtime permissions: scan uses BLUETOOTH_SCAN on API 31+; scan uses foreground ACCESS_FINE_LOCATION on API 23–30; API below 23 has no runtime request. Client connection requests CONNECT on API 31+. GATT server start requests CONNECT and ADVERTISE on API 31+. Legacy connect/advertise permissions are install-time before API 31. The Flutter screen explains the operation before native requests it. Native reports requestable denial vs permanently denied (history plus `shouldShowRequestPermissionRationale`), never proceeds on denial, and offers application settings; returning from settings refreshes actual grants and never auto-restarts radio work. Pending permission dialogs do not leave a scan/server running; an action resumes only when the Activity is foregrounded. This code is source-only and the actual target/API behavior remains unverified.

### Identity and trust

An identity is a public-key byte sequence with a domain-separated SHA-256 fingerprint. A fingerprint is an identifier, not proof that a peer owns its key. Trust is an explicit user confirmation of the full fingerprint through an out-of-band authenticated comparison; scanning/connecting never creates trust. Trust records pin exact public-key bytes, are scoped to G2-C, and support explicit revocation. A different key for an already trusted fingerprint/peer is a replacement attempt and fails closed; rotation requires revoke plus a new explicit trust ceremony. A future authenticated session must bind the exact peer key/fingerprint into its handshake transcript and session object.

#### Required identity/trust lifecycle (designed, not implemented)

1. **Local identity:** Generate a G2-C-only keypair on first explicit setup. Never read or reuse production identity keys. The public-key fingerprint is SHA-256 of a canonical, algorithm-tagged key encoding with a G2-C domain prefix; the existing generic helper is only a raw-byte fingerprint and must be upgraded before use as a security identifier.
2. **Android Keystore:** Keep private identity material non-exportable where the chosen protocol/key type is supported by the device's AndroidKeyStore provider. `KeyGenParameterSpec` is available from API 23, so API 27 has the Android Keystore framework, but the exact key purpose/curve/provider support must be verified on API 27 devices. In particular, do not assume a Keystore key can be used for every static DH operation required by a Noise library. If the chosen protocol needs a key type/purpose unsupported on API 27, do not silently write a plaintext private key or downgrade. Either use an explicitly reviewed Keystore-wrapped encrypted software key with documented in-process exposure, or declare that protocol unsupported on that device.
3. **Peer first contact:** Discovery/advertisement/connection only yields an untrusted candidate. Complete an authenticated protocol handshake that proves possession of the remote static identity key; then show both canonical fingerprints and require an explicit out-of-band comparison/confirmation before changing peer trust to trusted. A service UUID or Bluetooth address is never identity.
4. **Persistence:** Persist only G2-C peer public identity, fingerprint, trust decision/time and format version in app-private storage protected for integrity/confidentiality by a Keystore-managed key. A private key is never stored in plaintext preferences/files. If Keystore access is lost/invalidated, fail closed and require explicit identity reset and re-trust; no plaintext fallback or silent key regeneration.
5. **Revocation/rotation:** Revocation deletes the trusted peer record and invalidates/tears down sessions bound to it. A changed public key at an existing identity/fingerprint is rejected; rotation requires explicit confirmation of the new key and a documented key-transition proof or out-of-band re-trust. Backup/restore must not silently restore stale trust or export private material.
6. **Session binding:** An authenticated session records the exact protocol/version, transcript hash, local and peer canonical public-key fingerprints, role and session-generation identifier. It can be trusted only if the authenticated handshake succeeds and the peer's key is explicitly trusted. New connection, rekey, timeout, disconnect, app pause, key change or revocation invalidates the prior session.
7. **Unknown peers:** A peer without a valid protocol identity proof and explicit current trust record remains unknown/untrusted; payload delivery is rejected. No trust-on-first-use or automatic trust is allowed.

Keep these as distinct state axes: **discovered** (temporary radio candidate), **connected** (GATT link), **service ready** (expected GATT schema/CCCD ready), **authenticated** (cryptographic peer proof and session established), **trusted** (user-approved pinned identity), and **disconnected**. The current Flutter/native source implements only the first three transport stages; `authenticated` and `trusted` are not produced by code. The existing process-local key pin abstraction is not durable or connected to the transport.

### Cryptographic protocol

Do not implement a bespoke handshake. No suitable vetted Android protocol dependency is present in the inspected app. Existing TypeScript Noise-like code is not accepted as a native implementation or dependency.

No cryptographic dependency was present in the Flutter or Android dependency declarations at baseline, and no candidate has been added. Candidate tradeoffs and blockers:

| Candidate | Potential fit | Current blocker / security condition |
|---|---|---|
| Maintained Noise Protocol Framework implementation for JVM/Android | Stream-friendly, explicit handshake patterns and transcript/prologue support can fit BLE records. | No specific artifact/version selected or independently verified. Must establish API 27 compatibility, Java/Kotlin support, license, maintenance/release history, protocol pattern semantics, test vectors, and identity-key integration. A primitive-only Noise implementation is not enough without correct static identity validation. |
| Android Tink | Maintained vetted primitives and key-management APIs can reduce primitive misuse. | It is not a complete authenticated BLE handshake protocol; composing ECDH, signatures, transcript binding, role binding, KDF, AEAD, replay handling, and teardown at app level would create a custom protocol. Not accepted as a shortcut. API 27 and exact version/dependency compatibility still require evidence. |
| Mutual-authenticated TLS over a BLE byte-stream adaptation | Mature record protocol, identity certificates, transcript integrity, and sequence handling. | TLS 1.3 platform availability is not guaranteed on API 27; certificate identity/pinning UX and adapting a record layer to bounded GATT writes/notifications adds substantial complexity. No platform TLS profile was verified for the full API 27 matrix. |
| Hand-rolled JCA ECDH/signature/HKDF/AEAD | Available platform crypto APIs. | Rejected: primitives do not supply protocol composition, downgrade resistance, transcript semantics, peer authentication, or robust replay/session lifecycle. |

#### Source evidence inspected (GitHub API, 2026-11-09)

- [Noise Protocol Framework specification repository](https://github.com/noiseprotocol/noise_spec) identifies revision 34 (`v34`, published 2018-07-11) in the inspected repository metadata. The framework is a specification, not a JVM/Android implementation or release guarantee.
- [rweather/noise-java](https://github.com/rweather/noise-java): repository metadata reports MIT, no GitHub releases or tags, last push 2024-03-28; its checked-in Maven POM says `1.0-SNAPSHOT`, compiler source/target 1.8. Its README calls it a plain-Java reference implementation using JCE and Java fallbacks. This is encouraging language/API compatibility evidence, but not evidence of API 27 provider behavior, current maintenance, published artifact provenance, complete review, or an independent audit.
- [jchambers/java-noise](https://github.com/jchambers/java-noise): repository metadata reports MIT, no releases or tags, last push 2025-04-02; its POM targets Java 17. The README states it is not yet published to an artifact repository and has not received an independent security audit. It requires provider support for X25519/X448 and ChaCha20-Poly1305 when those algorithms are selected. Therefore it is not selected for an API-27 Android app on available evidence.
- [tink-crypto/tink-java](https://github.com/tink-crypto/tink-java): repository metadata reports Apache-2.0, active repository, release `v1.24.0` dated 2026-10-16 (latest release observed), and an Android example whose Gradle file sets `minSdkVersion 23`. This is source evidence that its example targets below API 27; it does not establish that Tink is a complete mutual authenticated key-exchange/session protocol. Tink offers reviewed primitives/building blocks, but assembling identity authentication, transcript, roles, replay, rekey and teardown in this app would be custom protocol composition and is not approved.
- Platform TLS (`SSLEngine`/Conscrypt) remains a candidate only in principle. No API-27 mutual-TLS profile, BLE record framing, certificate UX, or identity-pinning interoperability evidence was verified in this inspection. TLS 1.3 availability on the full minimum-API matrix is specifically unresolved.

These are repository-source/metadata observations, not a security audit, vulnerability review, compatibility test, or dependency approval. Repository push timestamps/releases do not by themselves establish adequate maintenance or independent review. The outbound-host restrictions and prohibition on builds mean no Maven artifact was downloaded/resolved and no API-27 compile/runtime test was performed.

Therefore **no cryptographic library or protocol is selected**. Before implementation, the owner and independent security reviewer must choose a concrete protocol and pinned artifact/source commit, review known advisories and provenance, verify API 27 key/provider behavior, licensing and transitive dependencies, run protocol vectors/interoperability, and approve the identity/trust, downgrade, transcript, session, replay, rekey and teardown design. No unauthenticated ECDH, fingerprint-only exchange, fallback, or BLE link-encryption substitution is allowed. The ADR deliberately provides no session keys or authenticated status.

### Protocol/data boundary

The current version-1 frame and fragment codecs perform strict bounds/order/length validation and reject malformed, duplicated, out-of-order, truncated, or expired reassembly. They have no cryptographic authentication, direction/session binding, or replay protection. Test frames are accepted only at the isolated G2-C transport callback, which currently discards them rather than forwarding to any application or production messaging. This is transport plumbing only, not a secure data plane.

### Inbound frame pipe and Dart link session (Increment 6, source only)

Inbound frames reach Dart on a dedicated additive EventChannel `com.dumanmessenger/g2c/frames` as
typed events `{role, type, counter, payload}`. The status channel and its schema are unchanged, and a
payload never enters the status map, the diagnostic log, or any string. The native counter is
per-connection and diagnostics-only; it is not replay protection. Dart re-validates role, type
(1..255), counter and payload (≤512 bytes) itself, keeps the bytes private in a single-consumer
stream, and surfaces a rejection as an explicit stream error rather than a silent drop. The Dart link
session (`lib/link/g2d_link_session.dart`) is a local lifecycle record only: `idle → connecting →
linkUp → serviceReady → framesFlowing → closed/failed`, a 128-bit CSPRNG identifier per connection
that is never reused, received/sent counters without payload retention, and teardown on disconnect,
pause, or protocol error. `authenticated` is permanently false, and no peer record, key material,
key derivation or trust decision is read, written or implied. Pause/hidden cancels the frame
subscription and closes the session; resume opens a fresh pipe and a fresh session. No handshake, key
agreement, encryption, replay protection or message path exists, and no gate moves. Nothing in this
increment was compiled or executed in the agent environment.

## Alternatives rejected

- Trust-on-first-discovery: rejected; Bluetooth addresses and service UUIDs are unauthenticated and can be spoofed.
- Treat Android BLE pairing/link encryption as E2E: rejected; it does not establish Duman peer identity or provide application-level identity/session binding.
- Reuse `src/crypto` or production identity/state: rejected; wrong runtime/boundary and unjustified cross-scope key reuse.
- Hand-roll ECDH/signature/HKDF/AEAD handshake: rejected; protocol composition and downgrade/replay defenses require an established reviewed protocol.
- Silent unauthenticated fallback: rejected; no secure-session state is exposed until handshake verification exists.

## Assumptions and limitations

Physical devices must support BLE GATT roles; peripheral capability is not universal. Android 8.1/API 27 lacks modern runtime Bluetooth permissions, but still requires legacy location permission for scanning under the existing manifest. Android 12+ permissions are explicit. Bluetooth transport and radio conditions are untrusted. This ADR does not establish production readiness, privacy guarantees for radio metadata, or resistance to compromised endpoints. No builds/tests/device checks have run.

## Phase 4 source-audit record (source inspection only)

The G2-C client/server/discovery, Flutter bridge/screen, MainActivity integration, manifest declarations and permission state mapping were re-read without running builds or runtime validation. The client retains callback identity/state gates and pending descriptor/write guards. Source inspection found two server-side idempotence/classification defects in the existing G2-C scope: duplicate `onNotificationSent` callbacks could advance a second fragment, and duplicate connected/service-added callbacks could reset connection progress or restart advertising. A pending-notification-index guard and service/peer duplicate guards were added. Generic “unavailable” operation errors also incorrectly mapped Bluetooth-disabled state to unsupported; the mapping now distinguishes `bluetooth_unavailable` from actual unsupported capability. These are source-level corrections only, not proof of platform callback ordering or notification delivery.

The Flutter screen uses actual native events and operation calls, displays opaque candidates and typed states, rejects an authenticated native status, and disposes its event stream and operations. API 27 source uses legacy Bluetooth permissions plus foreground ACCESS_FINE_LOCATION for scanning; modern Android permission requests are operation-specific. App Gradle still delegates min/target SDK to Flutter defaults, and API 27 provider/platform behavior remains unverified. The server callback is still shared across GATT-server lifecycles; stale callbacks across a rapid stop/restart cannot be excluded by source inspection alone and must be specifically observed on owner devices. GATT and permission behaviors are not compiled or runtime-validated.

No code establishes identity, trust, a secure session, replay protection, or a production data path. The raw-byte identity helper is not canonical protocol identity, the trust seam is process-local and disconnected from GATT, and no private key lifecycle exists. No production key reuse or plaintext private-key fallback is added.

### Exact evidence still required before protocol work

- A pinned dependency coordinate/version or immutable source commit, artifact provenance and transitive dependency inventory; current Noise Java coordinates/releases are not verified and the Tink Android artifact coordinate was not resolved.
- License and maintenance/advisory review for the exact artifact, not just repository-level metadata.
- API 27 Android provider support for required key types, purposes and operations; Kotlin/JVM packaging plus tested vectors/interoperability on the minimum-API matrix.
- A selected protocol pattern/profile with explicit mutual authentication, canonical identity binding, transcript/role/downgrade binding, replay defense, session key derivation, rekey/expiry/teardown semantics and certificate/trust UX as applicable.
- Independent security review evidence and written owner/security approval of the complete protocol and key lifecycle. No custom handshake or dependency addition is authorized before these gates.

## Consequences and next decisions

Phase 2 source provides G2-C client/server and filtered discovery, foreground cleanup, GATT service/CCCD setup, and bounded bidirectional fragmentation. Phase 3 adds a focused TEST-ONLY Flutter control screen and operation-scoped Android permission requests/settings remediation. Phase 4 records a source-only audit and Windows owner handover guide. Phase 5 adds connection-state revalidation, a bounded privacy-safe diagnostics ring, an explicit status-refresh control, and the test-fixture corrections recorded in [G2-C-ACCEPTANCE-CHECKLIST.md](G2-C-ACCEPTANCE-CHECKLIST.md).

Validation status: the owner has since run `flutter analyze` (passed), `flutter test` (67/67 passed), and `flutter build apk --debug` (succeeded) on Windows, and reports that the BLE workflow works on two physical phones. Those results are owner-reported and are recorded, with their provenance limits, in [G2-C-ACCEPTANCE-CHECKLIST.md](G2-C-ACCEPTANCE-CHECKLIST.md#3-recorded-results); the agent environment cannot compile or run any of it. Protocol selection remains BLOCKED, and the identity/trust lifecycle above is a design only. Authenticated sessions, persistent key/trust, replay protection, secure data plane, negative tests, independent security review, and security-scope acceptance remain future gates. Transport success is not security: never describe this foundation as secure communication.

#### Candidate evidence matrix (review status, not approval)

| Candidate / exact identity | Source and authoritative docs | License / maintenance evidence | API 27 and Kotlin/JVM evidence | Mutual auth, identity/transcript, replay, session keys | Independent security review and unresolved evidence |
|---|---|---|---|---|---|
| Noise Framework specification v34 (not a dependency) | `noiseprotocol/noise_spec`, and the Noise spec at `https://noiseprotocol.org/noise.html` | Specification repository metadata inspected; not an implementation license/maintenance claim | No Android/JVM compatibility claim; Kotlin would require a separately selected implementation | Framework patterns can describe static-key authentication, transcript hashing and symmetric transport; concrete pattern/configuration, identity policy, replay semantics and session lifecycle depend on implementation and protocol choice | No implementation review is implied by a specification. Need pinned implementation, vectors/interoperability and review of pattern, identity binding, replay/rekey/teardown |
| `com.github.rweather:noise-java` — no verified release version; checked-in POM is `1.0-SNAPSHOT` | `https://github.com/rweather/noise-java`; repository README/POM were inspected | MIT metadata; no GitHub release/tag observed; last push 2024-03-28 | POM source/target Java 8 and plain-Java/JCE description are source evidence only. API-27 provider/key-operation behavior, Android packaging and Kotlin integration are unverified | Noise implementation may provide framework operations, but selected pattern, static identity binding, transcript/prologue, replay/rekey/session behavior must be independently assessed; no app binding exists | No independent audit established by inspected evidence. Need pinned source/artifact provenance, advisories, API-27 vectors/device tests and independent review |
| `com.github.jchambers:java-noise` — no published artifact/version verified | `https://github.com/jchambers/java-noise`; README/POM inspected | MIT metadata; no release/tag; last push 2025-04-02; README states unpublished and not independently audited | POM targets Java 17; API-27 runtime/provider support is not established. Kotlin/JVM source integration is conceivable but dependency publication is unresolved | Depends on Noise pattern and provider algorithms; X25519/ChaChaPoly support is required for those choices. Identity/transcript/replay/session integration is not established for this app | README explicitly disclaims independent audit. Need published immutable artifact/provenance, API-27 algorithm/provider evidence, vectors and independent review |
| `com.google.crypto.tink:tink-android` / Tink Java release `1.24.0` (release observed 2026-10-16; exact Android artifact coordinate/transitive resolution not verified here) | `https://github.com/tink-crypto/tink-java`; repository release and Android example inspected | Apache-2.0 metadata; active repository and dated release are maintenance signals, not an audit finding | Checked-in Android example declares minSdk 23; that is not a verified G2-C API-27 build. Kotlin/JVM calls are possible in principle; no dependency was resolved | Primitives/building blocks, not the required mutual-authenticated BLE session/record protocol; identity/transcript/replay/session composition here would be custom protocol work | No claim that a release/audit covers this application composition. Need exact artifact provenance/advisories, API-27 chosen primitive/key support and an approved complete protocol—not merely primitives |
| Platform mutual TLS / Conscrypt — no exact artifact/profile selected | Android TLS/Conscrypt documentation and implementation were not inspected sufficiently in this phase | No license/version/maintenance conclusion established for a candidate package | API-27 mutual-auth TLS profile, provider availability, Kotlin integration and GATT record adaptation not verified | TLS can provide protocol-level certificate authentication/transcript/record sequencing when correctly configured, but identity pinning, certificate lifecycle and record transport mapping remain unspecified; no replay/session policy approved | No independent review or compatibility evidence gathered. Need a pinned supported profile/provider, certificate UX/identity binding, API-27 interoperability and independent review |

No candidate meets the evidence/approval bar. In particular, “mature,” repository activity, a license label, a minSdk in an example, or framework capabilities do not establish independent review or suitability for this app. Required next evidence is an exact immutable dependency/source identity, authoritative docs, license and transitive provenance, maintenance/advisory review, API-27 key/provider tests, mutually authenticated identity/transcript semantics, replay/session/rekey/teardown behavior, vectors/interoperability, and written owner plus independent security approval. No dependency or handshake has been selected or added.
