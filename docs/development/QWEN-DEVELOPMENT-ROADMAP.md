# DumanMessenger — Development Roadmap (Qwen Work Desktop agent)

**Status of this document:** prepared as part of the Qwen Work Desktop handoff increment.
**Grounding:** (a) the repository snapshot inspected when this file was written — a **stale,
single-commit snapshot at `83606d58…`** (the merge of PR #4 into `main`) with a large
pre-existing uncommitted G2-C/G2-D overlay in the working tree; (b) the owner-reported milestone
state, which is **ahead of that snapshot** (milestone chain ending at `32584e4`, "monotonic BLE
diagnostic events") and exists only on `origin` (`refs/heads/arena/94329f0d-dumanmessenger` →
`32584e42…`, verified by `git ls-remote origin` on 2026-11-09). **Verify your actual checkout
before acting on any phase.** Nothing in this file is a source-of-truth substitute for the repo.

**Audience:** Qwen Work Desktop (via the `dumanmessenger` skill) and the owner.
**Companion documents:** `docs/development/qwen/dumanmessenger/SKILL.md`,
`docs/development/QWEN-WORK-DESKTOP-HANDOFF.md` (same directory as this file),
`docs/development/DUMAN-DEVELOPMENT-GOVERNANCE.md` (owner-approved governance policies),
`AGENTS.md` (repo root).

---

## Product context and hard boundaries

DumanMessenger is an Android-first Flutter app (Android + iOS intended; **no macOS/Xcode available**).
It targets offline, serverless Bluetooth/mesh messaging. The repository also contains a TypeScript
mesh simulator, a Dart simulator, a Vite/React visualiser, and the root `Makefile`/`make.ps1`
local pipeline for that tooling. The **phone app** under `mobile/app/` is where current milestone
work lives (BLE, identity, storage). Do not confuse simulator evidence with phone evidence.

Milestone state (**owner-reported**, not present in the snapshot used to write this file — verify
in your checkout):

- Identity generation and My Identity UI (Ed25519 + X25519).
- Conversations with persistence; rename/delete.
- Peer binding and **encrypted peer persistence** (AES-256-GCM slots, Keystore-protected).
- Explicit user rejection-decision handling (trust decisions).
- Dart-owned Link Session (`3d4c24f`).
- Link Session hardening and lifecycle fixes (`b406b6c`, `eeca6f1`, `239dda7`).
- Native BLE frame delivery and lifecycle handling.
- Native two-device instrumentation test (`98564573`) + Kotlin compilation fix (`082be5c`).
- Two-device PowerShell validation runner `scripts/validate-ble-two-device.ps1` (`1b3fbc4`).
- Monotonic BLE diagnostic events (`32584e4`).

Current BLE validation status (owner-reported; **do not overstate**): the instrumentation APK and
the app APK build successfully on the owner's Windows machine; the two-device runner exists; the
first real two-device test failed with Central write accepted by the API but no callbacks and
`transport_write_timeout` after ~15 s; a later run with timestamped diagnostics showed the same
symptom; a source-only investigation of the Android 8.1 callback path produced **hypotheses, not a
proven root cause**. BTSnoop forensics (run `20261210-054623`, both captures structurally valid)
found: handle `0x000b` on 3 mirrored 8-byte dynamic-CID records; 20 peripheral-only large records on
reserved handle `0x0ff1`, PB=2, apparent L2CAP length 28 mismatching payload sizes — **not valid
connection traffic as represented**; no CID-`0x0004` (ATT) record identified; the tested link's
handle unproven; **no root cause established**. The proposed count-only/header-only extraction has
not been run.

Cryptographic protocol work (handshake, authentication, session keys, replay protection, forward
secrecy, E2EE) is **out of scope of every phase below unless the owner explicitly authorizes it**.

---

## Phase 0 — Agent handoff and environment verification

- **Objective:** confirm Qwen Work Desktop can safely and correctly operate on this repository
  before any change.
- **Prerequisites:** the handoff increment is committed and pushed (see
  `QWEN-WORK-DESKTOP-HANDOFF.md` — at the time this file was written it was **not yet committed**;
  complete that first); the owner's checkout is synced to the branch tip (`git fetch && git status`).
- **Tasks:**
  1. Verify branch/HEAD/upstream/worktree (`SKILL.md` §1). Record initial SHA in the first report.
  2. Verify tooling: `flutter --version` (expect stable 3.47.8), `adb version`, `adb devices -l`,
     Android SDK location, `tool/ci` availability, `.\make.ps1 doctor` result (record summary).
  3. Verify presence of milestone artifacts **without modifying them**:
     `scripts/validate-ble-two-device.ps1`, `mobile/app/android/app/src/androidTest/`,
     `reports/mobile/` latest G2 evidence, `docs/mobile/` ADRs, `artifacts/` layout.
  4. Confirm Qwen Work has the `dumanmessenger` skill installed and that it loads
     (installation options in the handoff document).
  5. Confirm where capture artifacts live locally (owner-side) — confirm existence, never open or
     copy payloads.
- **Acceptance criteria:** written evidence pack (in the report/PR description) listing versions,
  device enumeration (aliases, **no serials**), branch/SHA, and confirmation that nothing was
  modified.
- **Validation commands:** `git rev-parse --abbrev-ref HEAD`, `git status -sb`, `flutter --version`,
  `adb devices -l`, `.\make.ps1 doctor` (summary only).
- **Risks / stop conditions:** wrong branch; dirty tree with unexplained changes; missing milestone
  files (wrong checkout/sync); missing skill install; missing devices → **stop, report, do not
  reconstruct from memory**.
- **Out of scope:** any app change; any device mutation; any test run beyond the doctor check.

## Phase 1 — Close the Increment 7B forensic investigation

- **Objective:** finish the read-only analysis of the two BTSnoop captures from run
  `20261210-054623` and attribute traffic to connections, without touching the app or devices.
- **Prerequisites:** Phase 0 done; captures exist on the owner machine; owner authorizes the
  extraction.
- **Tasks:**
  1. **Count-only / header-only extraction** (produce a small tool or documented manual steps —
     owner's call; no production code): capture time ranges; max `cum_drops`; presence/handle/role/
     status of HCI_LE_Connection_Complete (Vol 4 Part E §7.7.65.1) / Enhanced (§7.7.65.10) events
     (note: if Enhanced is unmasked, legacy is not sent); ACL handle census per capture; direction
     counts for the 20 large records; CID census incl. any CID-0x0004 count; hash comparison of the
     3 mirrored small records **without printing payloads**.
  2. Decide, from evidence, whether handle `0x000b` is the tested connection (connection-complete
     event handle + role + status + BR/EDR-vs-LE consistency + time-window overlap).
  3. Attribute or reject the 20 anomalous records (PB=2, reserved handle `0x0ff1`, length/CID
     mismatch): system traffic, malformed controller output, or invalid capture representation —
     **one hypothesis selected only with supporting evidence; otherwise all remain open.**
  4. Write the finding as `reports/mobile/G2-B-BTSNOOP-EXTRACTION.md` (or next-increment name) with
     evidence tables and explicit unknowns.
- **Acceptance criteria:** both captures re-analyzed with count-only outputs; handle attribution
  decided or explicitly marked unresolved with reasons; no payload bytes or identifiers in the
  report; zero changes to code, devices, or captures.
- **Validation evidence:** the extraction report + owner-verified tool output (hashes/counts).
- **Risks / stop conditions:** captures missing/corrupt → stop; any temptation to "fix" framing in
  production →** forbidden; any need to print payloads/identifiers → ask owner; attribution
  ambiguous after extraction → document, do not force a conclusion.
- **Out of scope:** BLE behavior changes; re-running the two-device test; ATT/MTU/write-type changes.

## Phase 2 — Identify and isolate the BLE write failure

- **Objective:** from Phase-1 evidence, formulate competing hypotheses for the write timeout and
  select the **smallest controlled experiment** that can discriminate them.
- **Prerequisites:** Phase 1 closed (or explicitly waived by owner with written rationale).
- **Tasks:**
  1. List ≥2 competing hypotheses with predicted observables (e.g., host→controller frame dropped
     at app boundary vs. controller-side failure vs. capture-path artifact vs. fragmentation/MTU
     interaction vs. lifecycle/assertion interaction).
  2. For each hypothesis, design the minimal experiment: instrumented log event, HCI snoop
     re-check, targeted instrumentation assertion, or config-only probe — **no production behavior
     changes beyond what the hypothesis tests**.
  3. Keep existing assertions and timeouts meaningful; do not relax them to obtain a PASS.
  4. Run each experiment one at a time; record rungs of evidence; stop on any surprise.
- **Acceptance criteria:** a written diagnosis (or narrowed set) with evidence per rung; explicit
  statement of what remains unproven; owner sign-off before any Phase-3 code changes.
- **Validation evidence:** experiment reports; instrumentation logs; capture re-analysis if used.
- **Risks / stop conditions:** experiments require weakening a test → stop; experiment scope creeps
  into protocol changes → stop; device/identity risk → stop; evidence contradicts the leading
  hypothesis → return to hypotheses, don't push forward blindly.
- **Out of scope:** MTU/write-type/timeout/permission changes "just in case"; test weakening;
  production source edits before Phase-3 authorization.

## Phase 3 — Repair and validate native BLE transport

- **Objective:** implement the minimal repair indicated by Phase 2 and validate it.
- **Prerequisites:** Phase 2 diagnosis accepted by owner; explicit authorization to change code.
- **Tasks (small, independently reviewable increments):**
  1. Implement the smallest code change that addresses the diagnosed defect; no drive-by refactors.
  2. Add/strengthen focused tests (unit → instrumentation as appropriate) that fail before, pass after.
  3. Build app + instrumentation APKs; run the two-device runner; capture artifacts.
  4. Run the runner enough times to bound flakiness; record every run, including failures.
  5. If a different defect surfaces, stop, document, and re-plan with the owner.
- **Acceptance criteria:** the two-device runner reports its PASS criteria on both physical devices
  across repeated runs; diagnostics show the previously-missing callback/frame; **no assertion,
  timeout, or test was weakened**; production BLE behavior changed only as diagnosed.
- **Validation evidence:** APK build outputs; runner logs per run; artifacts/<run-id> with
  monotonic BLE diagnostic events showing the full write path; report at rung 6 only.
- **Risks / stop conditions:** intermittent PASS (report as intermittent; do not claim fixed);
  scope growth; any change touching identity/storage; CI/hook pressure → refuse.
- **Out of scope:** Dart EventChannel/Link Session changes (Phase 4); crypto; release builds
  (owner's call); unrelated BLE cleanup.

## Phase 4 — Dart/native integration validation

- **Objective:** prove exactly which layers are covered: native GATT transport ↔ Flutter
  EventChannel ↔ Dart Link Session, without claiming more than was tested.
- **Prerequisites:** Phase 3 PASS or explicit owner waiver.
- **Tasks:**
  1. Verify native transport frame delivery in isolation (native instrumentation test) and record
     its exact boundary; verify Dart EventChannel delivery in isolation; verify Link Session state
     machine against both.
  2. Map each existing test to its rung; write the layer×evidence matrix into the increment report.
  3. Fix integration gaps in small increments (fixtures/fakes for Dart-side tests; no device needed
     for Dart-only layers).
  4. Only then attempt a product-level manual flow on devices — observed and reported as product
     behavior, not as security validation.
- **Acceptance criteria:** layer×evidence matrix published; each claimed layer has ≥1 test/artifact
  at its appropriate rung; zero claims about messaging/security beyond the evidence.
- **Validation evidence:** `flutter test` output; instrumentation logs; matrix in `reports/mobile/`.
- **Risks / stop conditions:** pressure to declare "end-to-end" from partial evidence; layer
  boundaries blur (native asserting Dart behavior) → stop, re-scope.
- **Out of scope:** session security/E2EE claims; performance benchmarking; release hardening.

## Phase 5 — Subsequent product roadmap (gated, owner-authorized)

- **Objective:** name remaining work without inventing it or implying it exists.
- **Prerequisites:** Phases 0–4 closed; owner authorizes the next increment.
- **Known gap areas (not implemented; scope only):**
  - Peer authentication and trust integration UX (import → verify binding → explicit trust decision).
  - Trusted-peer-gated features; substitution/rotation handling beyond current pin semantics.
  - Session security: handshake, session keys, replay protection, forward secrecy — **blocked until
    explicit owner authorization**; protocol design review required before implementation.
  - Message delivery semantics (acks, retries, ordering, persistence under relay/DTN scenarios) —
    only after transport and session layers are proven.
  - iOS support: requires macOS/Xcode access the owner does not currently have — do not schedule,
    do not claim feasibility dates.
  - Media/PTT/mesh-routing tracks in the root simulator remain research artifacts; porting them to
    the phone app is a separate program.
- **For each authorized area:** objective, prerequisites, tasks, acceptance criteria, evidence,
  risks, and explicit out-of-scope — authored as its own increment file in `docs/mobile/` before
  code begins. Never start crypto work implicitly.
- **Out of scope:** any date promises; any claim that unimplemented functionality exists; any
  cryptographic implementation without written owner authorization.

---

## Cross-phase rules (all phases)

1. **Evidence ladder applies everywhere** — no rung skipped, no claim inflated.
2. **Git hygiene:** pathspec commits; push to current branch only; no CI; no hook edits; ff-only.
3. **Real-data safety:** Keystore/identity/peer/conversations are untouchable; fixtures only.
4. **Artifacts stay local:** captures, bugreports, payloads, serials never enter the repo.
5. **Increment rhythm:** small increment → build/tests → evidence in `reports/mobile/` → commit →
   push → owner validation → next increment.
6. **When stuck:** stop, write down what is known at which rung, ask the owner. A stopped agent is
   recoverable; a wrong assertion baked into evidence is not.

## Documentation maintenance

This roadmap is the current-state document. Update it **only** in the QA-handoff increment that
changes state (e.g., Phase 1 completion), never as a drive-by edit inside a code increment. Keep
`SKILL.md` stable (constraints), this file current (state), and the handoff document accurate
(registration + first task + limitations). Note the preparation environment caveat at the top of
this file until a checkout verified against `32584e42…` refreshes it.