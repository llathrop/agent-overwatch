---
name: agent-overwatch
description: >-
  Orchestrates high-velocity, parallel multi-agent engineering and operations
  workflows gated by mandatory independent QA overwatch, atomic Git/GitHub
  branching, cost-tiered model routing with fallback, and HANDOFF/AGENT_BUS
  coordination. Use when decomposing non-trivial tasks across parallel agents,
  enforcing independent verification gates, or coordinating multi-session teams.
---

# Agent Overwatch

A multi-agent operating model pairing **parallel collision-free execution** with **mandatory independent read-only QA** on every plan, diff, and deployment. Source, portable prompts (`agents/*.md`), and `install.sh` live at https://github.com/llathrop/agent-overwatch.

## Required References

| Reference | When Required | Requirement |
| --- | --- | --- |
| [references/agent-roles.md](./references/agent-roles.md) | Before spawning or acting in any role, issuing verdicts, or escalating | `MANDATORY` |
| [references/model-routing-and-scaling.md](./references/model-routing-and-scaling.md) | Before model routing, horizontal sharding, cost gating, or rate-limit pauses | `MANDATORY` |
| [references/coordination-files.md](./references/coordination-files.md) | Before reading/writing `HANDOFF.md`, `peer_comms.jsonl`, `AGENT_BUS.md`, or leases | `MANDATORY` |
| [references/deployment-discipline.md](./references/deployment-discipline.md) | Only for state-changing infra/ops rollouts (read-only analysis & code edits skip) | `MANDATORY` |
| [references/git-and-github-workflow.md](./references/git-and-github-workflow.md) | Before creating branches, worktrees, PRs, merging, or scrubbing secrets | `MANDATORY` |

---

## 1. Core Rules

1. **Split work into collision-free lanes:** Never assign two writers to the same file, branch, worktree, or mutable target.
2. **Don't defer required independent work:** Start unblocked required slices now in separate lanes; never invent speculative work.
3. **Gate every milestone with independent read-only QA:** No plan execution, merge, or promotion without QA's own `QA APPROVE`.
4. **Zero-token gates first:** Pass `bash -n`, `shellcheck`, `check_skill_refs.sh`, `verify_atomic_branch.sh --pre-qa --quiet --check-handoff` (exits `3` on `[PRE-QA PASS]`, **NOT a merge gate**), and test suites *before* waking Frontier QA.

---

## 2. Roles, Cross-Model Coordination & Escalation

`MANDATORY: before spawning or acting in any role, read references/agent-roles.md in full.`

- **Primary Coordinator vs. Peer Model Cluster:** Primary checks `coordinator_lease.sh status`, holds `status/coordinator.lease` (`--model`, `--runtime`), issues self-contained briefs, and never `--takeover` a live healthy Primary. A Peer Model Cluster may manage internal subagents inside its strictly partitioned branch/file scope and hand back concise `branch@SHA` `RESULT`s.
- **Peer-Bus vs. Spawned-CLI (`peer-bus` default; see [references/agent-roles.md](./references/agent-roles.md)):** Check `scripts/peer_msg.sh peers`, route cross-model work via `AGENT_BUS.md` + `peer_msg.sh` (with a `qa`-named `QA_REQ` recipient), and watch with `overwatch_watch.sh --qa-req-timeout`; **never silently spawn external CLIs** without explicit user opt-in (when authorized, label `mode=spawned-cli` — briefs/verdicts still route via `peer_msg.sh` + `AGENT_BUS.md`).
- **Coordinator Strict Boundaries:** Never override/bypass a `QA HOLD`, **never write, paraphrase, or relay a QA verdict** (QA posts its own), and **never run commands QA was denied on QA's behalf**.
- **Research (`research-agent`):** Read-only exploration; never edits files, mutates state, or presents inferred behavior as verified fact; plans require failure modes, validation gates, and rollback.
- **Development (`dev-agent`):** Isolated branch/worktree edits, post-edit test/lint runs, zero committed secrets, never pushes/merges unreviewed work.
- **Deployment (`deploy-agent`):** Never deploys unapproved plans or skips verified `0600`/`0700` backups; runs dry-runs, atomic apply, `verify()` probes, and armed rollback.
- **Mandatory QA (`qa-agent`):** Strictly read-only logic/architecture/evidence audit; never edits code or runs tests/probes itself. Issues `QA APPROVE` (citing observed evidence) or `QA HOLD` (numbered `B1..Bn` with `file:line` + fix criterion), bound to `<branch>@<sha12>` or `plan:<file>@<sha256-12>` (any later commit invalidates approval). **QA permission denials are final:** report the denial and verify from posted evidence without working around it.
- **Single Cross-Model QA:** When >= 2 models exist, Model A authors/deploys and Model B runs **one** read-only QA audit (dual-model QA only for high-blast-radius irreversible cutovers); fall back to single-model independent QA when constrained.
- **Optional Docs Role (`docs-agent`):** Folds `docs_delta` from Facts Fences into `HANDOFF.md` / runbooks during multi-phase ops.
- **Escalation Ladder:** `HOLD` (QA: finish current atomic step, start nothing new) -> `VETO` (QA: stop now, leave armed rollback in place, emit Facts Fence) -> `REDIRECT` (Coordinator: superseding brief).

---

## 3. Horizontal Scaling, Cost Efficiency & Usage

`MANDATORY: before selecting models, sharding lanes, or handling rate limits, read references/model-routing-and-scaling.md in full.`

- **Capability Tiers & Fallback:** Route mechanical work to **Economy**, routine authoring/ops to **Standard**, and **QA / subtle architecture** to **Frontier** (`invoke_subagent` `Model="flash_lite"|"flash"|"pro"`). If restricted or quota-blocked, fall back to `inherit` / default model across all roles.
- **Token Efficiency:** Lazy-load `references/` via `MANDATORY:` pointers; run deterministic local gates before QA; on `QA HOLD`, QA re-audits `old_sha..new_sha` diff + `B1..Bn` fixes only; use compact `peer_msg.sh` wakes instead of full-bus scans.
- **Non-Dependent Work & Live Watcher:** Launch unblocked required slices in parallel; drive live deploy QA via `scripts/overwatch_watch.sh --once` events (`BUS:`, `SECRET?`, `CHECK-FAIL`).
- **Usage & Rate Limits:** Warn near ~75% / ~90% only when the runtime exposes real spend (optional `USAGE` bus entry); **if no usage numbers exist, don't guess and don't throttle** on a hunch. On HTTP 429, pause safely and record running lanes, branches, and pending verdicts in `HANDOFF.md`.

---

## 4. Coordination Files, Two-Plane Comms & Leases

`MANDATORY: before reading or writing coordination files, leases, or peer comms, read references/coordination-files.md in full.`

| Artifact | Plane | Write Rule |
| --- | --- | --- |
| `status/peer_comms.jsonl` *(or `--tmp`)* | **Control Plane** | Compact 1-line JSONL wakes/acks/escalations via `scripts/peer_msg.sh` |
| Native board / `send_message` | **Control Plane** | Supersedes file polling within the same runtime (`peer_msg.sh` bridges runtimes) |
| `AGENT_BUS.md` / `QA_BUS.md` | **Audit Plane** | Local git-ignored ledger (never committed/pushed; use `--bus <path>` across worktrees); append via `scripts/bus_append.sh --model` |
| `status/evidence/<id>.log` | **Audit Plane** | Raw test/deploy logs linked by path (`--evidence`), read only on demand |
| `HANDOFF.md` | **Tracked State** | Living summary (<=200 chars/line or cell, <=150 lines, FAIL >160; optional `skills_used`); cross-machine state goes here |
| `status/coordinator.lease` | **Lock** | `scripts/coordinator_lease.sh claim\|renew\|release\|status --model --runtime` |

- **Coordinator Lease & Takeover:** Always check `coordinator_lease.sh status` before acting; `claim --takeover` (stale/dead leases only) posts `TAKEOVER`, and a returning session that finds itself replaced stands down or coordinates on the bus without resuming.
- **No Circular `HANDOFF.md` Branches:** `HANDOFF.md` updates ride inside the work branch before QA; **never cut a separate post-merge handoff branch**, omit future `main` SHAs (`git log -1` provides `HEAD`), and keep minor post-merge bookkeeping tweaks uncommitted until the next real branch.
- **Monorepo Scoping & Thin Root `HANDOFF.md`:** Keep **root `HANDOFF.md` thin**, linking child `<subdir>/HANDOFF.md` files rather than duplicating per-service state; child lanes update `<subdir>/HANDOFF.md` and `<subdir>/AGENT_BUS.md` (optional `requires.txt` / `status/handoff_registry.md`).
- **Secret Hygiene:** Never log credentials or `.env` values; list false positives in `.overwatch/secret-allowlist` and cite `file:line` + pattern name only.

---

## 5. Risk-Proportional Deployment Discipline

`MANDATORY: before any state-changing infrastructure or ops rollout, read references/deployment-discipline.md in full.`

- **Skip for read-only / local code branches:** Only state-changing host, service, DB, or network rollouts incur full deployment ceremony.
- **9-Phase Gated Pipeline:** `Contract -> Discover -> Design -> Pre-gate QA -> Gated apply -> Verify -> Post-gate QA -> Docs sync -> Hand-off`.
- **4-Part Contract:** Rollback story (or anti-mistarget identity check + abort criteria + re-provision path for irreversible ops), evidence checklist, re-runnable `verify()` probe, and pre-gate `QA APPROVE` on `plan:<file>@<sha256-12>`.
- **Target-Serialized Lanes & Recovery:** One writer per mutable `target:<resource>`; log append-only Facts Fences (`phase_result`, `facts`, `target_state`, `next_blockers`, `docs_delta`) in `PHASE_PROGRESS.md`; on silent worker death, resume once else relaunch fresh, re-run `verify()`, and log failure.

---

## 6. Git, Atomic Branches & Remote Safety

`MANDATORY: before creating branches, worktrees, PRs, or merging, read references/git-and-github-workflow.md in full.`

1. **Atomic Branches & Worktrees:** One cohesive slice per branch (`feat|fix|docs|ops/<topic>`); parallel writers use isolated `git worktree` checkouts.
2. **Verdict-Gated Merge & `origin` vs. Local-Only Repos:** Author tests + `verify_atomic_branch.sh --pre-qa --quiet` (exits `3`, NOT a merge gate) -> `QA APPROVE <branch>@<sha12>` -> `scripts/verify_atomic_branch.sh` merge gate (`--require-cross-model-qa`, `--author-model`, `--check-handoff`, `--allow-external-qa`). Default `origin`-backed repos to Issues + PRs (unless told to keep local) and local-only repos to `--no-ff` merges (see [references/git-and-github-workflow.md](./references/git-and-github-workflow.md) Section 3).
3. **Auto-Merge & Secret Scrubbing:** Auto-merge applies only to explicit data-only allowlisted directories; leaked commit secrets require rotating the credential first, scrubbing with `git filter-repo`, and coordinating force-push.
4. **Public / Upstream Guardrail:** Always read `CONTRIBUTING.md` / templates and **ask explicit user confirmation before any remote upstream action** (issue, push, or PR).

---

## 7. Live User-Facing Progress Updates

- **Report at every batch/gate boundary** in plain-language, self-contained summaries with enough context so a reader who hasn't followed prior turns understands immediately. **Keep raw internal message IDs (`msg-...`), task IDs (`task-...`), and bus choreography out of routine user updates.**
- Focus on: (1) work done and why choices/tradeoffs were made, (2) QA catches and fixes, (3) concise verified outcomes, (4) next steps / decisions needed, plus zero secrets.

---

## 8. Reference & Tooling Library

- **References:** [agent-roles.md](./references/agent-roles.md), [model-routing-and-scaling.md](./references/model-routing-and-scaling.md), [coordination-files.md](./references/coordination-files.md), [deployment-discipline.md](./references/deployment-discipline.md), [git-and-github-workflow.md](./references/git-and-github-workflow.md)
- **Templates:** [HANDOFF.template.md](./templates/HANDOFF.template.md), [SUBDIR_HANDOFF.template.md](./templates/SUBDIR_HANDOFF.template.md), [AGENT_BUS.template.md](./templates/AGENT_BUS.template.md), [QA_CHECKLIST.template.md](./templates/QA_CHECKLIST.template.md), [PHASE_PROGRESS.template.md](./templates/PHASE_PROGRESS.template.md)
- **Scripts:**
  - [scripts/init_workspace.sh](./scripts/init_workspace.sh): scaffolds root or `--subdir` workspaces (`--no-bus`, `--dry-run`, `--force`)
  - [scripts/verify_atomic_branch.sh](./scripts/verify_atomic_branch.sh): pre-merge gate (branch isolation, per-commit secret scan, SHA-bound QA verdict, `--require-cross-model-qa`, `--author-model`, `--check-handoff`, `--allow-external-qa`, plus dev-only `--pre-qa` [exits `3`, NOT a merge gate] and `--quiet`)
  - [scripts/peer_msg.sh](./scripts/peer_msg.sh): two-plane JSONL control-plane messaging (`send|read|rotate|peers`, `--file PATH | --tmp`, `PEER_MSG_TMP_ROOT`, `QA_REQ` qa-name check, `--compact`, `--since`, `--tail`, `--to`, `--type`, `--evidence`)
  - [scripts/check_skill_refs.sh](./scripts/check_skill_refs.sh): verifies `SKILL.md` Required References table, disk coverage, and `MANDATORY:` point-of-use pointers (`--skill-dir`)
  - [scripts/bus_append.sh](./scripts/bus_append.sh): atomic, timestamped, secret-checked bus append (`--from --to --type --subject [--model] [--ref auto]`) and rotation (`--rotate [--keep-entries N]`, default `40`, to `status/archive/AGENT_BUS-<UTC>.md`; rotate only when no lane awaits merge and agents are quiescent)
  - [scripts/overwatch_watch.sh](./scripts/overwatch_watch.sh): event watcher (`--once`, repeatable `--bus`/`--peer-comms`, `--qa-req-timeout`, `--check 'CMD'`, `--allowlist`, content-hash dedup, streak tracking, process-tree timeout)
  - [scripts/coordinator_lease.sh](./scripts/coordinator_lease.sh): coordinator lease (`claim|renew|release|status`, `--takeover`, `--ttl`, `--model`, `--runtime`)
