# ADR-G2D-AUTH-SESSIONS-READINESS — Authenticated Peer Sessions & E2E Security: Reconciled Recommendation (Increment 12)

**Status: DESIGN AND READINESS ONLY — NO CRYPTOGRAPHY ACTIVATED.** No dependency was added, no
handshake/session/encryption code exists or runs, no identity/binding/trust/BLE/message wire behavior
changed, and no message is authenticated or end-to-end encrypted by this increment. This document is a
recommendation that **requires owner approval and independent security review before any implementation**.

- **Date:** 2026-12-15
- **Branch:** `qwen` (starting HEAD `4f300406211d249da800604da7131b02198478e5`)
- **Author:** development agent (QwenWork), autonomous Increment 12
- **Reconciles / updates (does not replace):**
  [G2-D-ARCHITECTURE-DECISION.md](G2-D-ARCHITECTURE-DECISION.md) (2026-11-09),
  [G2-D-SECURITY-ARCHITECTURE-PLAN.md](G2-D-SECURITY-ARCHITECTURE-PLAN.md),
  [PROTOCOL-IMPLEMENTATION-SPEC.md](PROTOCOL-IMPLEMENTATION-SPEC.md) (DMP 0.1),
  [THREAT-MODEL.md](THREAT-MODEL.md),
  [G2-D-TRUST-AND-VERIFICATION.md](G2-D-TRUST-AND-VERIFICATION.md),
  [G2-D-IDENTITY-KEY-MANAGEMENT.md](G2-D-IDENTITY-KEY-MANAGEMENT.md),
  [G2-D-LICENSE-AND-DEPENDENCY-REVIEW.md](G2-D-LICENSE-AND-DEPENDENCY-REVIEW.md).
- **Companion (detail):** [G2D-AUTH-SESSIONS-DESIGN.md](G2D-AUTH-SESSIONS-DESIGN.md) — source-grounded
  current state, threat deltas, target architecture, wire format, migration, verification plan.

## 1. Why this increment exists (what changed since the 2026-11 design docs)

The G2-D design docs and DMP 0.1 were written around 2026-11-05/09, against an earlier codebase and a
**multi-hop mesh** target. Since then Increments 8–11 landed real code that the design must now account
for, and the evidence must be re-checked. Concretely, versus the docs' assumptions:

| Design-doc assumption | Actual current source (verified 2026-12-15, see companion §1) |
|---|---|
| Identity keys are provider-owned / "the record never generates key material" | Identity keys are **already generated in software** by the existing `package:cryptography ^2.7.0` (Ed25519 + X25519), Keystore-**wrapped** at rest (alias `g2d.identity.keys.v1`). `identity_key_provider.dart:82-103`, `MainActivity.kt:86-91` |
| A "versioned signed self-binding" is a future target | A v1 binding **already exists**: Ed25519 signs X25519 under domain `DumanKeyBinding/v1`, with a generation/digest rotation chain. `key_binding.dart:126,130,334-374` |
| No message transport yet | An **application envelope v1 + frame type 40 + unauthenticated ACK + dedup + bounded retry** shipped in Increment 11 and passed a two-device run. `g2d_message_envelope.dart`, `g2d_message_delivery.dart` |
| A mesh/relay with route envelopes is the near target | The app is **1:1 direct BLE only**; there is no relay, no route envelope, no destination token in code |
| A peer-trust ladder with `sessionEstablished`/`identityAuthenticated` exists | `trust_state.dart` defines that model but it is **unwired** — no code path produces those states; the live path is `binding_trust.dart` + `peer_binding_repository.dart` |
| Central `libsignal-android` artifact lagging repo tags | **Still lagging:** Maven Central latest is `0.86.5`, metadata age ~1 year (re-checked 2026-12-15) |

The net effect: the security architecture is no longer purely prospective — a real (unauthenticated)
messaging path now exists, so an authenticated layer must be designed to **coexist with and upgrade** it,
not against a hypothetical blank slate. This ADR re-anchors the recommendation to that reality.

## 2. Decision summary (recommendation, not approval)

| Question | Recommendation in this increment |
|---|---|
| Protocol family for the **end-to-end** authenticated session | **Signal protocol** — X3DH initial agreement + Double Ratchet — via the official **`org.signal:libsignal-android`** (Rust core, JNI). Unchanged from G2-D; re-validated. |
| Is it integrated / active? | **No.** No dependency, no code, no behavior change. |
| Noise for the end-to-end session | **Not selected** (unchanged): no maintained, published, reviewed JVM/Dart implementation was found that could be pinned without shipping unaudited crypto (§4). |
| Noise for the **per-hop link** (DMP 0.1 §4/§6) | **Deferred.** The current app has no relay/mesh; a per-neighbor Noise link layer is premature. Revisit only when relays are a real feature. |
| MLS (RFC 9420) | **Not now.** Group/delivery-service protocol; unnecessary for 1:1 offline. Revisit for group messaging. |
| Post-quantum (PQXDH / ML-KEM) | **Design as a versioned upgrade**, not a v1 requirement; bundle sizing (~1.5 KB KEM) forces multi-fragment exchange on the 512-byte frame. |
| Existing identity keys as the protocol identity root | **Partially — see §5.** The Ed25519 identity key can serve as libsignal's `IdentityKey`; the existing separately-generated X25519 is **not** a drop-in libsignal prekey. |
| What may proceed with no crypto | The inert, provider-agnostic identity/binding/trust foundation already in the app (unchanged). |

## 3. Protocol candidates — why this choice for *this* app (1:1 offline BLE)

Assessed against the current, real constraints (Android API 27 floor + API 31, no server, both devices
present at first contact, 512-byte frame / 2048-byte reassembled message, no Mac/iOS toolchain yet):

- **Signal (X3DH + Double Ratchet) — recommended.** Gives mutual authentication bound to a long-term
  identity key, forward secrecy and post-compromise recovery via the ratchet, out-of-order/duplicate
  message handling, and offline initiation through prekeys. It is the only candidate that supplies FS +
  PCS **and** an authenticated session without Duman writing a ratchet. Caveats carried from G2-D: AGPL-3.0
  (owner-accepted), upstream states third-party use is **unsupported** and APIs may change, and the
  *composition* (bundle exchange over BLE, trust ceremony, storage, replay) is Duman's responsibility and
  is **unreviewed**. X3DH/PQXDH/Double-Ratchet are Signal specs (not IETF RFCs); the properties above hold
  only for the specific configured modes, not "because it is Signal."
- **Noise (`XX`/`KK`) — not selectable on evidence.** The framework is sound for an interactive mutual
  handshake between two present devices, and Noise Explorer validates *patterns*, but no maintained,
  published, reviewed implementation (JVM or Dart) was found that can be pinned. Adopting it now means
  hand-writing the handshake/ratchet/session — the exact custom-protocol outcome the milestone forbids.
  (Refreshed 2026-12-15: `rweather/noise-java`, `jchambers/java-noise` remain as G2-D found them; a pub.dev
  `noise_protocol_framework` exists but its provenance/maintenance/audit could **not** be verified this
  session — pub.dev fetch was blocked — so it is **not** a basis to change the decision.)
- **MLS (RFC 9420, Standards Track 2023) — over-engineered here.** Group key agreement + delivery-service
  model; two phones 30 cm apart need none of it. Revisit only for real group messaging.

## 4. Cryptographic library evaluation — evidence (checked 2026-12-15)

| Candidate | Exact identity + evidence observed | License | Assessment for Duman (design-only) |
|---|---|---|---|
| **`org.signal:libsignal-android`** (official) | Maven Central **latest `0.86.5`**, POM: `packaging=aar`, deps `libsignal-client:0.86.5`, `kotlin-stdlib:2.1.0`, `kotlinx-coroutines-android:1.10.2`; "Metadata Age: 1 year ago" (central.sonatype.com, 2026-12-15). Repo `signalapp/libsignal`; G2-D recorded repo tag `v0.106.2` (2026-11-05). Upstream README: *"Use outside of Signal is unsupported… APIs subject to change without notice."* minSdk 23, ABIs arm64-v8a/armeabi-v7a/x86_64/x86 (declared). | AGPL-3.0 | **Recommended E2E provider**, gated. Central lag vs repo tags is a real reproducibility risk → must pin an exact version + SHA-256 (gate D2-c). JNI load on API 27 32-bit is *declared*, not *observed* (gate D2-b). |
| **pub.dev `libsignal`** (v up to 7.4.1) & `dart_signal_protocol` | Surfaced via search 2026-12-15; **not** published by Signal (Signal's official Android artifact is the Maven AAR; there is no first-party pub.dev package). Direct pub.dev page fetch was **blocked (HTTP 403)** this session, so publisher, maintenance, and audit status are **UNVERIFIED**. | unknown | **Do NOT adopt.** A package *named* libsignal is not the Signal library. Treat as third-party/unofficial; any use requires provenance + audit verification in a future spike. Recorded as an open question (§7 D-10). |
| **`cryptography` (pub.dev)** — already used | App depends on `cryptography: ^2.7.0` (`pubspec.yaml:18`), used for software Ed25519/X25519/AES-GCM. Google-maintained Dart crypto; pure-Dart with optional `cryptography_flutter` (BoringSSL) acceleration. | BSD-3 (package) | **Primitives only — keep for identity key generation.** It is NOT a messaging protocol; it does not provide X3DH/Double Ratchet/session/replay state. Must not be mistaken for a secure-messaging system. |
| **Tink (`tink-android` 1.24.0, 2026-10-17)** | Google-maintained, Apache-2.0; AEAD/HKDF/keyset primitives + wire formats (G2-D §3.2). | Apache-2.0 | **Storage/record AEAD candidate** under a reviewed design; not a session protocol. |
| **libsodium / Conscrypt / Android Keystore** | Platform + mature primitive libs (G2-D §3.2). | varies | Correct home for wrapping keys / hardware-backed signing where available; not an authenticated messaging protocol. |

**Evidence limits (stated honestly):** pub.dev blocked direct fetches (403) during this increment, so the
pub.dev `libsignal`/`noise_protocol_framework`/`dart_signal_protocol` entries are sourced from search
snippets only (URLs + version strings observed 2026-12-15) and are explicitly **unverified**. Maven Central
and the libsignal POM were read directly. No package was added to `pubspec.yaml` or any Gradle build file.

## 5. Identity compatibility analysis (Phase E.1 — the key new finding)

The current app holds: an **Ed25519** identity keypair (signing), a **separately generated X25519**
agreement keypair, and a **v1 Ed25519→X25519 signed self-binding** (`DumanKeyBinding/v1`), all Keystore-wrapped
at rest. Mapping this onto Signal/libsignal:

1. **Ed25519 identity → libsignal `IdentityKey`:** compatible in *type* (libsignal's identity key is Ed25519).
   The existing public key can be imported; the private key is available in-memory after Keystore unwrap.
   This lets the long-term identity **remain the trust root** without regenerating it (owner decision D-3).
2. **Existing X25519 "exchange key" ≠ a drop-in libsignal prekey.** libsignal's X3DH derives its identity DH
   contribution from the identity key and expects its **own** Signed PreKey (X25519, signed by the identity in
   *Signal's* SPK signature format) and optional One-Time PreKeys. Duman's X25519 is signed under a *different*
   domain (`DumanKeyBinding/v1`, not Signal's `Signatures.sign(SigInfo, SPK)`), and Signal's X3DH identity DH is
   not simply Duman's separate X25519. **Do not assume the conversion is safe.** Recommendation: reuse Ed25519 as
   the identity root; let libsignal **manage fresh SPK/OPK**; keep the existing custom binding as the app-level
   device-binding (or migrate it to the DMP §3 COSE_Sign1 v2 binding under review). Re-expressing the existing
   X25519 as a Signal SPK, if ever desired, is a **reviewed, versioned** future step — not silent reuse.
3. **Ed25519↔X25519 relationship** (whether to derive one from the other, as early Signal did, or keep them
   independent as now) is a **crypto-review item**, not an implementation detail. Keeping them independent
   (current) is defensible; feeding both to libsignal naively is not.
4. **At-rest protection is preserved:** libsignal needs plaintext keys in memory during use; that is compatible
   with the existing Keystore-wrapped storage pattern (unwrap → use → re-wrap). No change to the six-slot,
   AES-256-GCM, generation-bound-AAD, alternating-slot store is required to host a future session store; a new
   session/identity store would be a **7th-style slot** following the same rules (design in companion §5).

## 6. Gates before any implementation (carried + added)

| Gate | Requirement | Status |
|---|---|---|
| **D2-a (build)** | Throwaway branch: add pinned `libsignal-android` AAR, move app to Java 21 + core-library desugaring, build debug **and** release on the owner's Windows toolchain | Open (owner-only; never built here) |
| **D2-b (device)** | Install on SM-G610F (API 27, 32-bit) + one API 31 device; run "load JNI, gen identity, sign, verify" self-check; record per device | Open |
| **D2-c (provenance)** | Pin exact artifact version + SHA-256; enumerate transitive deps/licenses; confirm the version resolves on Central given the observed lag | Open |
| **D1 (profile)** | X3DH vs PQXDH for v1; OPK policy; session ordering; bundle framing on G2-C | Open |
| **D-NEW-1 (identity mapping)** | Reviewed decision on Ed25519-as-IdentityKey import and SPK/OPK ownership (§5); no silent key reuse/conversion | **Added by this increment** |
| **D-NEW-2 (pub.dev packages)** | Verify provenance/maintenance/audit of pub.dev `libsignal`/`noise_protocol_framework`/`dart_signal_protocol` before considering them; default = do not use | **Added by this increment** |
| **D-NEW-3 (envelope coexistence)** | Decide v2 wire scheme that never reinterprets Increment-11 envelope v1 / frame type 40 (companion §6) | **Added by this increment** |

## 7. Required owner decisions (concise list; recommended default in bold)

1. **Protocol architecture** — Signal X3DH/PQXDH + Double Ratchet for E2E, via official libsignal. **Recommended: approve Option A direction, keep Noise/MLS deferred.**
2. **Library/provider** — official `org.signal:libsignal-android` pinned + SHA-256, bridged via MethodChannel. **Recommended: official artifact, not any pub.dev "libsignal".**
3. **Long-term identity root** — keep the existing Ed25519 identity key as the trust root. **Recommended: yes (reuse Ed25519; do not regenerate).**
4. **Prekeys / async initiation** — adopt libsignal-managed SPK/OPK. **Recommended: yes; do not repurpose the existing X25519 as an SPK without review.**
5. **1:1 vs future group** — **Recommended: 1:1 now; defer MLS/group until a real requirement.**
6. **Session persistence / device-loss** — **Recommended: persist ratchet/session state in a new Keystore-wrapped slot with crash-safe commit; no exportable recovery phrase in v1 (explicit owner call on backup).**
7. **Peer revocation / key-change UX** — **Recommended: fail closed to "identity changed"; never silently overwrite a pinned fingerprint (per G2-D-TRUST-AND-VERIFICATION).**
8. **Backward compatibility / migration** — **Recommended: additive, non-destructive; v1 plaintext messages remain readable and labeled unverified; new sessions start fresh; no silent reinterpretation of type 40.**
9. **Cross-platform interop** — **Recommended: same Rust-core libsignal on iOS later; keep the design platform-neutral at the interface, and record iOS consequences now (companion §8).**
10. **pub.dev crypto packages** — **Recommended: treat as unverified; do not add.** (New this increment.)
11. **PQXDH timing** — **Recommended: design the upgrade path, ship classical X3DH first.**

Do not implement any decision above until it is explicitly approved.

## 8. What must never be claimed (carried from G2-D §13, restated for current code)

- That DumanMessenger is end-to-end encrypted, authenticated, or "secure messaging." It is **not** — the
  Increment-11 ACK is unauthenticated and the transport is unencrypted.
- "G2-C / the BLE link is secure." It is a validated transport for payloads; link pairing is not message auth.
- "We use Ed25519/X25519/libsignal, therefore it is secure." Naming primitives or libraries is not evidence.
- That a valid binding signature proves a remote person's identity or trust (binding ≠ trust ≠ human-verified).
- "Design reviewed" or "code reviewed" before an independent review; "production-ready"/"verified peer" in any UI string before that review is signed.
- Any of the `trust_state.dart` states (`identityAuthenticated`, `sessionEstablished`) as achieved — that model is unwired.

## 9. Confirmation

This increment added **documentation only**. No production cryptographic behavior was activated; no new
dependency was introduced; no identity, Keystore, binding, trust, message-envelope, delivery, or BLE wire
behavior was changed; no secrets, keys, device identifiers, or addresses were recorded. See the companion
[G2D-AUTH-SESSIONS-DESIGN.md](G2D-AUTH-SESSIONS-DESIGN.md) for the implementation-ready detail, and the final
report for the exact diff and validation.

## 10. Sources (checked 2026-12-15 unless noted)

- Signal X3DH spec: https://signal.org/docs/specifications/x3dh/ (rev 1, 2016-11-20)
- Double Ratchet spec: https://signal.org/docs/specifications/doubleratchet/ (rev 1, 2016-11-20)
- PQXDH spec: https://signal.org/docs/specifications/pqxdh/ (rev 3, 2023-05-24, upd 2024-01-23)
- libsignal repo (README "unsupported" note; releases): https://github.com/signalapp/libsignal
- libsignal-android on Maven Central (latest 0.86.5, POM/deps, metadata age): https://central.sonatype.com/artifact/org.signal/libsignal-android (2026-12-15)
- Noise Protocol Framework: https://noiseprotocol.org/noise.html (rev 34, 2018-07-11); Noise Explorer: https://noiseexplorer.com/
- MLS: RFC 9420, https://www.rfc-editor.org/rfc/rfc9420 (Standards Track, 2023-07)
- `cryptography` (Dart) package: https://pub.dev/packages/cryptography (app pins `^2.7.0`, `pubspec.yaml:18`)
- pub.dev `libsignal` / `noise_protocol_framework` / `dart_signal_protocol` listings (search-observed; direct fetch blocked, unverified): https://pub.dev/packages/libsignal , https://pub.dev/packages/noise_protocol_framework , https://pub.dev/packages/dart_signal_protocol
- RFC 7748 (X25519), RFC 8032 (Ed25519), RFC 9052/9053 (COSE), RFC 8949 (CBOR) — referenced by DMP 0.1
