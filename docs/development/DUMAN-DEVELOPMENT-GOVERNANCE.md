# DUMAN DEVELOPMENT GOVERNANCE — Policy Reference

**Status:** Authoritative reference for the development-governance policies approved by the
project owner. This document is the **primary source** for these policies; the agent-instruction
files (`AGENTS.md`, `SKILL.md`, the roadmap) point here rather than restating them.
**Scope:** Development process and agent decision-making governance **only**. It does not authorize
product-feature development, and it does not weaken any technical or security boundary established
elsewhere.
**Audience:** The Qwen development agent and the owner.
**Companion documents:** `AGENTS.md` (repo root),
`docs/development/qwen/dumanmessenger/SKILL.md` (operating contract),
`docs/development/QWEN-DEVELOPMENT-ROADMAP.md` (phases and current state),
`docs/development/QWEN-WORK-DESKTOP-HANDOFF.md` (registration and limitations).

## Precedence and how to use

- These policies govern **how** the agent decides, validates, prioritizes, tests, documents, and
  declares readiness.
- They operate **within** the hard boundaries already set by `AGENTS.md` and `SKILL.md` — safe Git
  usage, the evidence ladder, the BLE/wire-format freeze, the Keystore/identity/real-data
  protections, and the explicit-authorization rule for security-protocol work. Where a boundary is
  relevant, this document **references** it rather than restating it, and the existing boundary
  always still applies.
- If a governance policy here ever appears to conflict with a security or real-data protection in
  `SKILL.md`/`AGENTS.md`, **the protection wins** and the agent stops and asks the owner.

## Decision register

| Policy | Title | Status |
|--------|-------|--------|
| POLICY 01 | Qwen execution independence | Approved |
| POLICY 02 | Risk-based validation | Approved |
| POLICY 03 | Development prioritization | Approved |
| POLICY 04 | Mandatory development-step size limits | **Not adopted (rejected)** |
| POLICY 05 | Physical device testing | Approved |
| POLICY 06 | Product development vs. security separation | Approved |
| POLICY 07 | Change-proportional documentation | Approved |
| POLICY 08 | Beta-readiness criteria | Approved |

---

## POLICY 01 — Qwen execution independence

The agent is **independent** in low-risk, reversible execution decisions, including:

- Choosing the implementation approach within the already-approved architecture.
- Fixing limited, well-scoped bugs.
- Choosing code structure and naming.
- Selecting and running the relevant tests.
- Correcting technical documentation.

The agent must still obtain **owner approval** for sensitive decisions, including:

- Security changes; core-architecture changes; protocol changes.
- Device identity and device-trust decisions.
- Sensitive storage; privacy; data deletion.
- Adding sensitive dependencies.

If the risk level of a decision is not clearly low, the agent must **escalate to the owner**
rather than decide on its own.

## POLICY 02 — Risk-based validation

Validation is scaled to risk across three levels:

- **Light** — `flutter analyze` + the relevant test.
- **Medium** — `flutter analyze` + the tests of the affected area.
- **Sensitive** — `flutter analyze` + the full relevant test suite + a risk review.

Rules:

- A test that is **necessary** must never be dropped in order to go faster.
- Tests **unrelated** to the change need not be re-run at every step.

## POLICY 03 — Development prioritization

Work is prioritized in this order:

1. Features essential to real messenger use.
2. Defects that block user use.
3. User-experience improvements.
4. Low-priority internal optimizations.

Re-auditing a feature that was already confirmed with sufficient evidence is **not** required
unless there is a new change or new evidence.

## POLICY 05 — Physical device testing

- Two-device (two-phone) testing is **mandatory** for changes that affect real device-to-device
  communication.
- Changes that are independent UI or local logic are confirmed with the relevant tests.
- The absence of a device must **not** block development of sections that do not require one.
- When a device is unavailable, report exactly this status string:

  `BLOCKED: Physical validation pending`

- A simulated test must **never** be presented as a successful physical test.

## POLICY 06 — Product development vs. security separation

Two independent tracks exist:

1. **Product-feature development** within the current architecture and the current security
   capabilities.
2. **Security design and implementation**, carried out in independent phases only after a formal
   owner decision.

Without owner approval, the agent must **not**:

- Introduce new cryptography into the product.
- Add a new security dependency.
- Enable E2EE.
- Perform peer authentication or any protocol change.

This reinforces — and does not replace — the security and real-data protections already stated in
`SKILL.md` §9 and `AGENTS.md`.

## POLICY 07 — Change-proportional documentation

- **Small UI change:** a sufficient explanation in the commit message.
- **Feature-behavior change:** update the relevant documentation.
- **Architecture / security / protocol change:** full documentation **and** an ADR.
- **Tests:** record the necessary and reproducible evidence.
- Avoid duplicate documentation and long reports that carry no practical value.

## POLICY 08 — Beta-readiness criteria

A beta version may be declared and released as ready only when **all** of the following hold:

1. Creating and managing conversations is usable.
2. Sending and receiving messages works.
3. Message persistence after app restart is reliable.
4. Delivery statuses and Retry behave correctly.
5. Search and message management are complete.
6. Connection drop/reconnect does not cause unacceptable breakage.
7. Basic accessibility and an acceptable UI are in place.
8. The real security capabilities and their limitations are honestly declared.
9. No unresolved critical or blocking issue remains.

Once these criteria are met, a usable **beta milestone** is declared; subsequent development may
then continue. Declaring beta readiness does not imply any security claim beyond what the evidence
at the appropriate ladder rung supports (see `SKILL.md` §7).

---

## POLICY 04 — Not adopted (rejected)

> **This is a record of a decision that was NOT approved. It is not an operative policy and must
> not be treated as one.**

POLICY 04 — a proposal to **mandatorily limit the size of development steps** — was **deliberately
rejected by the owner**. Accordingly:

- **No new limit** is imposed on the size of development steps.
- The **current step structure is preserved** without any new mandate.
- This rejected proposal **must not be presented** as an executable policy in any increment,
  report, or future document.

---

## Non-negotiable boundaries (unchanged by this document)

This governance document does **not** alter the existing hard boundaries, which continue to apply
in full and are defined authoritatively in `AGENTS.md` and `SKILL.md`:

- No changes to Flutter/Android product code, features, BLE behavior, or wire format without the
  authorization those documents require.
- No changes to Keystore, identity, peer binding, or persistence semantics.
- No new cryptography or security dependencies; no E2EE; no peer authentication or protocol change
  without explicit owner authorization (see POLICY 06).
- No destructive Git operations; no new clones or worktrees; pathspec-only commits; fast-forward
  pushes to the current branch's upstream.
- Evidence honesty is unchanged: never claim above the rung that licenses the claim.
