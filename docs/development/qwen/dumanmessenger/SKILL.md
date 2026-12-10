---
name: dumanmessenger
description: Repository-specific operating contract for the DumanMessenger Android-first Flutter app — safe Git workflow on the arena/94329f0d-dumanmessenger branch, Windows/PowerShell + Flutter/Android validation ladder, two-device BLE testing discipline, real-data/Keystore protections, and evidence-honest reporting. Triggers on any task inside the DumanMessenger repository.
---
# DumanMessenger — Qwen Work repository skill

You are working on **DumanMessenger** (`eTarikhi/DumanMessenger`), an Android-first Flutter
application intended for Android and iOS. The owner works on Windows 11 with Flutter stable
3.47.8, a local Android SDK, and connected Android devices. There is **no Mac and no Xcode** —
never propose iOS builds, tests, or "just try it on iOS" steps.

This skill is the operating contract for that repository. It is not generic coding advice.
When this skill and a task instruction conflict, stop and ask the owner; never silently pick one.

## 0. Read these first, every session

1. `docs/development/QWEN-DEVELOPMENT-ROADMAP.md` — current state, phases, what is in/out of scope.
2. `AGENTS.md` at the repository root — the universal rule summary this skill mirrors.
3. `git log --oneline -15` and `git status -sb` — verify reality before planning anything.
4. `README.md` and `roadmap/roadmap.md` — product context (the simulator is *not* the phone app).

Never assume the branch, HEAD, or cleanliness from this file. **Verify every session.**

## 1. Repository identity and branch workflow

- Remote: `origin` = `https://github.com/eTarikhi/DumanMessenger.git`
- Working branch: **`arena/94329f0d-dumanmessenger`** (fixed; do not rename, do not switch,
  do not create a different branch — the owner creates the branch for new agents)
- Branched from `main` at `83606d58ca106496f2da56f5a5676efa0868c0d4`.
- Push **only** to `origin/arena/94329f0d-dumanmessenger`. Never force-push. Never push to `main`.
- Do not create or use additional clones or worktrees. Do not touch `/home/user/w1`-sibling paths
  or any `/home/user/DumanMessenger`-style duplicate that is not the owner's configured checkout.
- The owner's local checkout lives on Windows 11 (path chosen by the owner; the path used to
  prepare this handoff was `/home/user/w1`). All paths in commands below refer to that checkout.

### Initial state verification (run before any task)

```powershell
cd <owner-repo-path>
git rev-parse --abbrev-ref HEAD     # expect: arena/94329f0d-dumanmessenger
git rev-parse HEAD                  # record it; must be the intended milestone or a fast-forward of it
git status -sb                      # record branch/ahead/behind and ANY dirty files
git status --porcelain=v1           # pre-existing work must be preserved, never "cleaned"
git log --oneline -15               # milestone history
git remote -v                       # expect only origin
flutter --version                   # expect Flutter stable 3.47.8
adb devices -l                      # record attached devices (do not print serials into docs/commits)
```

If the branch is wrong, the tree contains unexpected changes, or the remote is unreachable:
**stop and report. Do not repair destructively.**

## 2. Safe Git usage

- Forbidden: `git reset --hard`, `git clean`, `git checkout -f`, `git restore`, `git stash`,
  `git rebase`, `git commit --amend`, `git push --force`, branch switching/deletion, and any
  history rewrite. If you believe you need any of these, the answer is almost always: ask the owner.
- Preserve pre-existing uncommitted work, exactly as found. Never "tidy up" files you did not create.
- Commit **only** the files belonging to the current increment, by explicit pathspec:
  `git add docs/development/QWEN-DEVELOPMENT-ROADMAP.md ...` then `git commit -m "..."`.
  Check `git diff --cached --stat` before committing; it must list exactly your increment's files.
- If the push is rejected (non-fast-forward, protected branch, hook failure): stop, report the
  exact output, ask the owner. Never bypass with `--force`, `--no-verify`, or by editing hooks.
- Repository hooks and workflows exist (`.githooks/pre-push`, `.github/workflows/`). **Do not
  modify, remove, or bypass them. Do not add CI workflows, hosted CI, or `act` configuration.**
- Commit per completed increment, push immediately after. Commit messages: short imperative
  summary consistent with history (e.g., the milestone style used by earlier increments).
- If the working tree is not safe (unexpected modifications, mixed uncommitted work you must not
  touch), stop and report rather than trying to repair it.

## 3. Windows / PowerShell execution conventions

- Owner shell is PowerShell (Windows PowerShell 5.1 or 7). Prefer `.ps1` entry points in the repo.
- Repo-root `make.ps1` is a **dispatcher** to a POSIX pipeline in `tool/ci/` (WSL2 preferred,
  then Git Bash, then MSYS2); exit codes propagate verbatim (0 ok / 1 failed / 2 partial /
  64 usage). `.\make.ps1 doctor` checks the machine. Do not reimplement pipeline logic in PowerShell.
- `docs/11-windows-11-workflow.md` and `docs/12-cli-cheat-sheet.md` describe the local toolchain
  and every command by task; consult them before inventing commands.
- The two-device BLE runner is `scripts/validate-ble-two-device.ps1` (added in milestone `1b3fbc4`;
  verify it exists at your HEAD — it is absent from the snapshot used to prepare this handoff).
- Paths with spaces: quote them. Device serials: never echo into docs or commits.
- Use isolated test fixtures and test-only storage in all experiments.

## 4. Flutter / Android build and validation workflow

From `mobile/app/`:

```powershell
flutter pub get
flutter analyze
flutter test
flutter build apk --debug
flutter build apk --release   # only when the owner asks; release signing uses the owner's setup
```

Android instrumentation (for the two-device native test) builds an **androidTest APK**
(`mobile/app/android/app/src/androidTest/`) separately from the app APK; both are needed for the
native instrumentation run. Gradle lives under `mobile/app/android/` (Kotlin DSL,
`build.gradle.kts`, wrapper `gradlew[.bat]` — verify the exact wrapper name at your checkout).
The app module uses namespace `com.example.duman_messenger` (as of the 0.1.0 scaffold;
confirm `mobile/app/android/app/build.gradle.kts` before relying on it).

Rules:
- Small, focused increments. One increment = one reviewable commit(s) + evidence.
- A build that compiles is **not** a test pass. A passing unit test is **not** a device test.
  A one-device run is **not** a two-device run. See the evidence ladder below.
- Never weaken, skip, or delete an assertion, timeout, or existing test to obtain a PASS.
  Fix the code or report the failure.
- Local validation against the pushed branch is the owner's final gate — expect re-review,
  not rubber-stamping.

## 5. Device discovery and role assignment (two-device BLE)

- Roles are assigned **explicitly per run**, never guessed:
  Peripheral = device running the GATT server; Central = device running the GATT client.
- Identify devices by owner-stated serials/aliases from `adb devices -l` output, one per run,
  recorded in the run's evidence file under `artifacts/ble-two-device/<run-id>/`.
- A "two-device validation PASS" requires the **native instrumentation test to actually complete
  on both physical devices** with the runner's PASS criteria — nothing else counts (see §7).
- If either device drops, the run is invalid; re-run, do not reinterpret a partial as a pass.
- The native instrumentation test and the app APK are different artifacts; both must be built,
  installed, and their logs captured. Do not confuse which log proves what.
- Never reuse the owner's real identity/Keystore/peer records on test devices; use fixtures or
  dedicated test identities created for the test.

## 6. Existing scripts and artifacts — use, don't reinvent

- `scripts/validate-ble-two-device.ps1` — the owner's two-device BLE validation runner
  (milestone `1b3fbc4`). Read it before modifying invocation; do not modify its criteria.
- `artifacts/ble-two-device/<run-id>/` — per-run evidence: runner logs, diagnostic events
  (milestone `32584e4` adds monotonic BLE diagnostic events), BTSnoop captures.
  - Example artifacts of the failed run `20261210-041046` and valid-structure run
    `20261210-054623` exist on the owner's Windows machine only; they are **not** in the repository
    and must not be committed.
- `reports/mobile/` — increment evidence and reconstruction reports; follow their naming and
  evidence-honesty style (`G2-*-EXECUTION-STATE.json`, `G2-*-RECONSTRUCTION-REPORT.md`, checklists).
- `docs/mobile/` — ADRs, acceptance checklists, architecture and validation plans. New docs go
  here; new increment evidence goes to `reports/mobile/`.
- `tool/ci/`, `Makefile`, `make.ps1` — local pipeline; usable read-only as reference.
- `skills/` at repo root — the repository's own homegrown capability contracts (`*.skill.md`);
  distinct from this Qwen skill and from Qwen Work's skill format.

## 7. Evidence-honesty ladder (load-bearing)

Claim exactly what the evidence shows, nothing more:

| Rung | Evidence | What you may claim |
|------|----------|---------------------|
| 1 | Source review / reading code | "Read", "appeared to", hypotheses only |
| 2 | `flutter analyze` / lint clean | Static checks pass |
| 3 | Compiles (`flutter build apk`, `:app:assembleDebug`, instrumentation build) | Builds |
| 4 | Unit/widget tests (`flutter test`) | Unit-level behavior on host Dart VM |
| 5 | APK installs; one-device launch | One-device launch only |
| 6 | Native instrumentation test completes on **both** physical devices | Native BLE transport evidence at HCI/framework boundary |
| 7 | End-to-end product flow (pairing → session → message) | Only with owner-witnessed device run |

Rules: source-review findings are hypotheses, never root causes. A native frame test proves a
frame on the transport boundary, not messaging, authentication, or encryption. Never say
"end-to-end works" from rungs 4–6. Never say "PASS", "root cause found", or "fixed" without the
rung that licenses it. State the rung of every claim. When in doubt, label it **unverified**.

## 8. Current BLE blocker — context, not a license to improvise

- First real two-device test (run `20261210-041046`): Peripheral GATT server started and accepted
  CCCD subscription; Central discovered service, completed CCCD setup; Central's small write was
  API-accepted (`writeCharacteristic()` returned true); **no** `onCharacteristicWrite()` callback;
  **no** Peripheral `onCharacteristicWriteRequest()`; Central timed out with
  `transport_write_timeout` (~15 s); both tests failed — no inbound frame arrived.
- A later instrumentation run with timestamped diagnostic events (`32584e4`) showed the same
  write-timeout symptom.
- Source review of the Android 8.1 callback path produced hypotheses, not a proof.
- BTSnoop forensics on run `20261210-054623` (both captures chain-valid): handle `0x000b` carries
  3 mirrored 8-byte dynamic-CID (`0x0041..0x0043`) records; 20 peripheral-only large records use
  reserved handle `0x0ff1` with PB=2 and mismatched L2CAP lengths — not valid HCI connection traffic
  as represented; no CID-`0x0004` (ATT) record observed; the tested connection's handle is not yet
  proven; **no root cause is established**.
- The proposed next diagnostic step is a count-only/header-only extraction from the existing
  captures (time range, `cum_drops`, connection-complete event handle/role/status, handle census,
  direction counts for the 20 records, CID-0x0004 count, hash comparison of the 3 mirrored records
  without payloads). **It has not been run.**
- Until that evidence exists (or the owner authorizes a specific controlled experiment):
  do **not** change MTU negotiation, write type, timeouts, fragmentation, permissions, or any
  production BLE source; do **not** weaken tests; do **not** claim diagnosis.

## 9. Security and real-data protections (mandatory)

Never reset, delete, clear, regenerate, rotate, overwrite, or replace:
- real device identities or private keys; Android Keystore entries; identity bindings;
  peer records or trust decisions; conversations/messages/real application data.

Never: `pm clear`; uninstall/reinstall workflows that risk app data; destructive storage ops;
identity regeneration "to fix a bug". Use isolated test fixtures/test-only storage.

Keep these layers distinct — never let evidence from one launder another:
local identity generation ≠ local self-binding (internal consistency only) ≠ peer binding
verification ≠ user trust decision ≠ BLE transport connectivity ≠ peer authentication ≠
session security ≠ message delivery ≠ end-to-end encryption.

- Self-binding proves internal consistency of local public keys only. Peer import verifies binding
  and fingerprint only. Neither establishes trust; neither proves the transport works.
- Never start cryptographic handshake, authentication protocol, session-key exchange, replay
  protection, forward secrecy, or E2EE work unless the owner **explicitly** authorizes it.
- Never alter existing encryption formats (AES-256-GCM slots, IVs, generation-bound AAD,
  alternating slots, Keystore protection) or real stored records (identity, identity_keys,
  conversations, messages, peers, bindings) as part of routine diagnostics.
- Device fingerprint = SHA-256("DumanDevice/v1" || Ed25519 public key), 64 lowercase hex.
  Exchange fingerprint domain = `DumanExchange/v1`. Identity: Ed25519 + X25519.
- Identity rotation and substitution handling must preserve existing pin/trust semantics.
- Never place private keys, Keystore material, device serials, full bugreports, HCI payloads,
  or per-user fingerprints of third parties into docs, commits, logs you author, or messages.

## 10. How to work in small increments

1. State the increment's goal and files in one paragraph; confirm scope (usually: docs + tests,
   never production BLE without Phase-2/3 authorization).
2. Inspect → plan → smallest change → local build/tests → evidence → commit (pathspec) → push.
3. Each increment ends with: what changed, what is proven at which rung, what remains unproven,
   next step. Put durable evidence in `reports/mobile/`.
4. If scope grows mid-increment, stop and split. Never smuggle unrelated fixes into an increment.

## 11. When to stop and ask the owner

Stop immediately when: the branch/tree is unsafe (§1); a push would be non-fast-forward or a hook
fails; any step risks real identity/Keystore/peer/conversation data; evidence would require weakening
a test; a BLE production change seems needed before diagnosis is complete; you need a two-device
run, a physical device, or capture artifacts; two increments' scopes blur; documentation would need
identifiers/payloads; the task requires crypto protocol work; you cannot verify a fact you would
otherwise assert. **Ask; do not guess.**

## 12. Handing back technical findings (for ChatGPT review)

When the owner asks to package findings for review fora conversation: a concise technical summary —
exact commands and their outputs (trimmed), exact file paths, exact commit SHAs, evidence labeled by
ladder rung, hypotheses labeled as hypotheses, unknowns labeled as unknowns. No secrets, no serials,
no payloads, no fingerprints of real third parties. Mark every external source you relied on with URL.

## 13. False-claim checklist (self-check before every report)

- Did I print serials/identifiers/payloads anywhere? Remove them.
- Did I claim PASS/root-cause/end-to-end from less than the licensing rung? Downgrade the claim.
- Did I assert a fact I did not verify (branch, SHA, device state, capture contents)? Mark it
  **unverified** or verify it now.
- Did I modify a test, assertion, timeout, hook, workflow, or CI file? Revert it (with owner consent
  if it's mixed into pre-existing work) and report.
- Did I create/modify anything outside this increment's pathspec? Report exactly what.
- Do my docs contradict the roadmap or this skill? Fix the contradiction, then re-check.

## 14. Related documents

- `AGENTS.md` (repo root) — universal rules summary.
- `docs/development/QWEN-DEVELOPMENT-ROADMAP.md` — milestone state, phases 0–5, acceptance criteria.
- `docs/development/QWEN-WORK-DESKTOP-HANDOFF.md` — installation of this skill into Qwen Work,
  first task, limitations.
- `docs/mobile/ADR-G2-C-ANDROID-SECURE-BLE-LINK.md`, `docs/mobile/G2-D-*.md` — BLE/identity architecture.
- `reports/mobile/` — executed evidence; read the latest before starting a resumed increment.