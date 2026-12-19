# AGENTS.md — DumanMessenger universal repository rules

Concise, tool-agnostic rules for any AI development agent working on this repository.
The authoritative operational detail for Qwen Work Desktop is the `dumanmessenger` skill
(`docs/development/qwen/dumanmessenger/SKILL.md`). This file must never contradict it, the
roadmap (`docs/development/QWEN-DEVELOPMENT-ROADMAP.md`), or the owner-approved development
governance policies (`docs/development/DUMAN-DEVELOPMENT-GOVERNANCE.md`) — the primary reference
for those policies. When two documents appear to conflict, stop and ask the owner — do not pick a
winner.

## Repository

- `eTarikhi/DumanMessenger` — Android-first Flutter app (intended iOS too; no macOS/Xcode available).
- Working branch: `arena/94329f0d-dumanmessenger`. Branch for new agents is created by the owner.
- Android app module: `mobile/app/` (Kotlin DSL; namespace `com.example.duman_messenger` — verify
  at your checkout). Product context: `README.md`, `roadmap/roadmap.md`.
- Windows 11 owner environment. Windows entry points: `make.ps1` (dispatcher to `tool/ci/` +
  `Makefile`; pipeline runs in WSL2/Git Bash/MSYS2), `docs/11-windows-11-workflow.md`,
  `docs/12-cli-cheat-sheet.md`.

## Session bootstrap (always, before planning)

1. `git rev-parse --abbrev-ref HEAD` — expect `arena/94329f0d-dumanmessenger`.
2. `git rev-parse HEAD` and `git status -sb` / `git status --porcelain=v1` — record state; preserve
   all pre-existing work.
3. `git log --oneline -15` — verify milestone state, never assume it.
4. `flutter --version` — expect Flutter **stable 3.47.8** (owner's toolchain).

If any check fails: **stop and report. Do not repair destructively.**

## Git rules

- Never: `reset --hard`, `clean`, `checkout -f`, `restore`, `stash`, `rebase`, `commit --amend`,
  force-push, branch switching/creation/deletion, history rewrite. Never touch `.githooks/` or
  `.github/workflows/`; add no CI configuration, ever.
- Commit only the current increment's files, by explicit pathspec. Verify
  `git diff --cached --stat` lists exactly those files before committing.
- Push only to the current branch's configured upstream; fast-forward only. Non-fast-forward or
  hook failure ⇒ stop, report, ask.
- No additional clones or worktrees. Owner's local validation against the pushed branch is the
  final gate.

## Evidence ladder (never claim above your rung)

source review → static analysis (`flutter analyze`) → builds (APKs) → unit/widget tests
(`flutter test`) → APK installs / one-device launch → **native instrumentation on both physical
devices** → end-to-end product flow. Each rung licenses only its own claims. Never claim
"PASS", "root cause", "end-to-end works", or "secure" from a lower rung. Label hypotheses as
hypotheses and unknowns as unknowns. A native frame test proves a frame on the transport boundary —
not messaging, not authentication, not encryption.

## BLE and two-device rules

- The BLE write failure (first two-device test) is **undiagnosed**. The forensic state and the
  pending count-only/header-only extraction are described in
  `docs/development/QWEN-DEVELOPMENT-ROADMAP.md` Phases 1–2. Until evidence supports a hypothesis:
  **no changes to MTU behavior, write type, timeouts, fragmentation, permissions, or production
  BLE source; no weakening/skipping/deleting of tests or assertions** to obtain a PASS.
- Two-device runs are owner-invoked via `scripts/validate-ble-two-device.ps1`; roles (Central /
  Peripheral) are assigned explicitly per run, never inferred.
- Capture artifacts (`artifacts/ble-two-device/<run-id>/`) live on the owner machine. Never commit
  bugreports, BTSnoop logs, raw HCI payloads, device serials, or identifiers.

## Security and real-data protections (mandatory)

Never reset, delete, clear, regenerate, rotate, overwrite, or replace: real device identities or
private keys; Android Keystore entries; identity bindings; peer records or trust decisions;
conversations/messages/real application data. Never use `pm clear`, uninstall/reinstall, or
destructive storage operations as a debugging shortcut. Use isolated test fixtures and test-only
storage.

Self-binding ≠ peer binding verification ≠ user trust decision ≠ BLE transport connectivity ≠
peer authentication ≠ session security ≠ message delivery ≠ end-to-end encryption. No evidence
from one layer licenses claims about another.

- Device fingerprint: `SHA-256("DumanDevice/v1" || Ed25519 public key)`, 64 lowercase hex.
  Exchange fingerprint domain: `DumanExchange/v1`. Identity: Ed25519 + X25519.
- Never start cryptographic handshake, authentication protocol, session-key exchange, replay
  protection, forward secrecy, or E2EE unless the owner **explicitly** authorizes it.
- Never alter existing encryption formats (AES-256-GCM slots, fresh IVs, generation-bound AAD,
  alternating slots, Keystore protection) or real stored records (identity, identity_keys,
  conversations, messages, peers, bindings).
- Identity rotation/substitution handling must preserve existing pin/trust semantics.

## Delivery style

Small increments; every increment ends with what changed, what is proven at which rung, what is
still unproven. Durable evidence goes to `reports/mobile/`; durable device/architecture decisions
go to `docs/mobile/`. Do not commit artifacts, captures, bugreports, or identifiers. When stuck,
stop and ask — never widen scope, never invent facts, never claim unverified results.

## Related documents

- `docs/development/qwen/dumanmessenger/SKILL.md` — Qwen Work Desktop operating contract.
- `docs/development/QWEN-DEVELOPMENT-ROADMAP.md` — phases 0–5 and acceptance criteria.
- `docs/development/DUMAN-DEVELOPMENT-GOVERNANCE.md` — approved development-governance policies (primary reference).
- `docs/development/QWEN-WORK-DESKTOP-HANDOFF.md` — registration, first task, limitations.
- `docs/mobile/` (ADRs, architecture, checklists), `reports/mobile/` (executed evidence).