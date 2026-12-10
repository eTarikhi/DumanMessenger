# DumanMessenger — Qwen Work Desktop Handoff

**Audience:** the owner (Windows 11). **Purpose:** what was created, how to register it in
Qwen Work, what to read first, and how to create the Qwen branch/commit from this increment.

**Prepared:** 2026-11-09, by the Arena agent on branch `arena/94329f0d-dumanmessenger`.

> **Read this first — environment caveat.** The workspace used to prepare these files was a
> **stale single-commit snapshot** of the repository (HEAD = `83606d58…`, i.e., `main`'s tip, one
> squashed commit) with a large **pre-existing uncommitted G2-C/G2-D overlay** in the working
> tree, and **without** the `/home/user/w1` checkout this handoff targets. `git ls-remote origin`
> (read-only) confirmed the real branch tip is `32584e42d130b366e163fe561591417fba8dce79`
> (`refs/heads/arena/94329f0d-dumanmessenger`). Consequently **this documentation increment was
> not committed or pushed from that workspace.** The files exist in the worktree at the paths
> listed below; make/verify the commit in your real checkout instead (exact commands in §6).
> Nothing else was modified.

---

## 1. What was created

| File | Purpose |
|------|---------|
| `AGENTS.md` (repo root, new) | Universal, tool-agnostic repository rules — summary mirror of the skill; links the other docs. |
| `docs/development/qwen/dumanmessenger/SKILL.md` (new) | The **Qwen Work Desktop Skill** — operational contract: verification, safe Git, Windows/PowerShell, Flutter/Android validation ladder, two-device BLE discipline, security/real-data protections, increment rhythm, stop conditions, ChatGPT handback. |
| `docs/development/QWEN-DEVELOPMENT-ROADMAP.md` (new) | Ordered Phase 0–5 roadmap from verified current state, with objectives, prerequisites, tasks, acceptance criteria, validation evidence, risks/stop conditions, explicit out-of-scope per phase. |
| `docs/development/QWEN-WORK-DESKTOP-HANDOFF.md` (this file) | Registration instructions, first task, limitations, branch/commit instructions. |

No application code, tests, build files, workflows (`.github/`), hooks (`.githooks/pre-push`),
CI configuration, or existing documentation was modified. No device, build, or test was run.

## 2. Which file to read first

1. This file (registration + commit).
2. `docs/development/QWEN-DEVELOPMENT-ROADMAP.md` — current state and phases; **Phase 0 first**.
3. `docs/development/qwen/dumanmessenger/SKILL.md` — the rules Qwen must operate under.

## 3. Qwen Work Desktop: skill format — what is verified and what is not

**Verified (official Alibaba Cloud documentation, `help.aliyun.com/zh/qwenwork/skills`, and
`alibabacloud.com/help/en/qwenwork/skills-management`; both consulted 2026-11-09):**

- A Skill is **a folder containing `SKILL.md`** (plus optional auxiliary files), described in
  natural language (name, trigger conditions, steps).
- Personal skills live in **`~/.qwenworkcn/skills/`** on Windows (CN edition; developers have also
  verified the international-edition convention `~/.qwenwork/skills/`, which QwenWork
  documentation does not state verbatim — treat the international path as **likely, unverified**).
- Installation routes documented by the vendor:
  1. In a QwenWork conversation, ask it to download/install a skill from a source and place it in
     `~/.qwenworkcn/skills/` — it installs it.
  2. Left-nav **「扩展」→「技能」** (Extensions → Skills) → the Skill marketplace (Skill 广场) — install.
  3. Same menu → **安装技能** ("Install skill") — manually upload `SKILL.md` and auxiliary files;
     it is recognized and loaded.
  4. The skills folder is **directly editable on the filesystem**; each skill is an independent
     folder (`SKILL.md` + optional files).
- Skills are invoked by automatic triggering, by `/` + name in the input box, or by naming the
  skill in a conversation. `@` adds context, it does **not** invoke a skill.
- **Organization/admin** skill management (not needed here) is stricter: skill ZIP with a top-level
  folder matching a lowercase/hyphenated technical name (≤64 chars), `SKILL.md` inside, ≤10 MB.
  The folder name in this repo is `dumanmessenger`, which also satisfies the technical-name rule.
- **Qwen Code is a different product** (`~/.qwen/skills/`, `./.qwen/skills/`); do not confuse it
  with Qwen Work (CN: `~/.qwenworkcn/skills/`).

**Not verified / do not assume:** the international-edition skills path; whether Qwen Work rescans
`~/.qwenworkcn/skills/` live or requires an app restart; any in-app "import from folder" button
(no such button is documented — use one of the three routes above); marketplace submission flows.
If none of the routes works, the fallback is: keep the `SKILL.md` content at hand and paste it as
the standing project instructions at the start of the Qwen conversation, noting it is a stand-in.

**Recommended registration (route 3 or filesystem copy):**

```powershell
# From the repository root, copy the skill folder into Qwen Work's skills directory:
$dest = "$env:USERPROFILE\.qwenworkcn\skills\dumanmessenger"
New-Item -ItemType Directory -Force $dest | Out-Null
Copy-Item docs\development\qwen\dumanmessenger\SKILL.md "$dest\SKILL.md" -Force
# International edition: substitute $env:USERPROFILE\.qwenwork\skills\dumanmessenger
# Then restart Qwen Work (local skills folder is editable directly; reload behavior is unverified)
# and confirm the skill activates for DumanMessenger tasks (automatic, or `/dumanmessenger`).
```

Alternatively use route 3 upload of the same `SKILL.md`, or ask QwenWork in a conversation to
install the skill from the repository path. Confirm activation with a harmless probe task
("verify this repository's state: branch, HEAD, status") and check it follows §1 of the skill.

## 4. Which branch/commit contains the handoff

**None yet — by necessity, not by omission.** The preparation workspace was a stale one-commit
snapshot (§0) while the real branch lives on origin at `32584e42…`. Committing the docs there would
(a) not fast-forward anything, (b) risk the large pre-existing uncommitted overlay, and (c) violate
the rule that pre-existing work is never swept into another increment.

**Required completion steps (owner or a correctly-synced Qwen session):**

```powershell
# In the real checkout (e.g., C:\path\to\DumanMessenger or the /home/user/w1 mount):
git fetch origin
git merge --ff-only origin/arena/94329f0d-dumanmessenger   # bring 32584e42… into local
git status -sb                                             # record state; do not proceed if dirty beyond your own work
# Copy the four handoff files from wherever they were saved (they are in this workspace's
# worktree under docs/development/... and AGENTS.md at root) into the synced checkout,
# preserving paths, then:
git add AGENTS.md docs/development/QWEN-WORK-DESKTOP-HANDOFF.md docs/development/QWEN-DEVELOPMENT-ROADMAP.md docs/development/qwen/dumanmessenger/SKILL.md
git status --porcelain=v1                                  # must list exactly these four files
git commit -m "docs: add Qwen Work Desktop handoff, roadmap and repository skill"
git push origin arena/94329f0d-dumanmessenger              # fast-forward; no force; no new branch
```

The owner then creates the Qwen branch from the resulting commit (e.g.,
`git switch -c <owner-chosen-branch-name>`) — **the agent must not create it; the owner will.**
Nothing is merged anywhere.

## 5. First Qwen Work task (recommended)

> "You are the DumanMessenger development agent. Read `docs/development/QWEN-WORK-DESKTOP-HANDOFF.md`
> and `docs/development/QWEN-DEVELOPMENT-ROADMAP.md`, load the `dumanmessenger` skill, and complete
> **Phase 0 — environment verification only**: report branch, HEAD SHA, upstream, worktree status,
> Flutter/Dart versions, `adb devices` (aliases only, no serials), presence of
> `scripts/validate-ble-two-device.ps1`, `androidTest/` sources, and the latest `reports/mobile/`
> G2 evidence. Change nothing. Do not commit. Then stop and wait for my approval."

Do **not** start Phase 1 (BTSnoop extraction) until the owner authorizes it; do not run the
two-device test; do not touch production BLE code.

## 6. Limitations and unverified assumptions

1. **These files were written in a stale snapshot** (HEAD `83606d58…`, one squashed commit, large
   pre-existing uncommitted overlay; `/home/user/w1` absent). Content was grounded in read-only
   inspection plus the owner-reported milestone state (labelled as such throughout the roadmap).
   Re-check every factual claim about repo contents against the synced checkout before relying on it.
2. **Milestone SHAs (`3d4c24f`…`32584e4`), the runner path
   `scripts/validate-ble-two-device.ps1`, and the `androidTest/` sources do not exist in the
   preparation snapshot**; they were verified only as owner reports and `git ls-remote` output
   (branch tip `32584e42…`). Treat as owner-reported, not inspected.
3. **The two BTSnoop captures from run `20261210-054623` were not inspected by this agent** (they
   are not in the repository); the forensic summary in the roadmap is owner-relayed analysis
   (consistent with the 7B-6 report from the same session) — label it accordingly.
4. **Qwen Work registration is documented, not executed here** — no Qwen Work installation exists on
   this machine; the `~/.qwenworkcn/skills/` placement, `/dumanmessenger` invocation, and app reload
   behavior must be verified by the owner on first install.
5. **International-edition skills path** (`~/.qwenwork/skills/`) is unverified; CN path is verified.
6. No claim is made about release readiness, E2EE, session security, or end-to-end functionality;
   none exists in this repository state.
7. `SKILL.md` intentionally contains **constraints, not temporary debugging state**; freeze it except
   in increments dedicated to agent-process maintenance.
8. Root `AGENTS.md` is a new, concise mirror; it does not replace `README.md`, `docs/`, or
   `reports/mobile/`. If a conflict ever appears between these documents, the owner resolves it;
   agents must stop and report, not pick a winner.

## 7. What the owner gets

A versioned operating contract for Qwen Work Desktop (`dumanmessenger` skill), an ordered,
evidence-laddered roadmap with explicit stop conditions, and this registration/recovery guide —
with the BLE forensic state, security constraints, and commit discipline that earlier increments
established, in one place. No application behavior changed; the deliverable is documentation and
process only.