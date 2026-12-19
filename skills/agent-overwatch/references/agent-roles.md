# Agent Roles, Brief Templates & QA Checklists

Execution playbooks, handoff contracts, and mandatory QA gates for `agent-overwatch`. Multi-agent + independent QA remain default (see `model-routing-and-scaling.md` for the narrow trivial-only exception).

---

## 1. Self-Contained Brief Template

A freshly spawned worker sees only its brief and the files it reads. Place static role/repo instructions at the top of the brief before variable task inputs for prompt-cache hits, and never omit scope or done checks:

```markdown
Role: <research-agent | dev-agent | deploy-agent | qa-agent>
Static Context: <stable repo invariants, skill/ref pointers>
Branch / Worktree: <e.g., feat/add-rate-limiter at ../wt-rate-limiter, or read-only>
Goal: <one sentence describing the exact outcome>
Owned Scope (may touch):
- <exact files, directories, services, or investigation questions>
Off-Limits (must NOT touch):
- <sibling files, main branch, prod hosts, other agents' worktrees>
Known Inputs & References:
- <paths, commit SHAs, board message IDs, issue numbers>
Verification / Done Criteria:
- <exact path-scoped tests, linters, dry-runs, or read-only checks>
Next Handoff:
- Report diff/results + evidence path to <qa-agent / coordinator> via <native channel or peer_msg.sh/AGENT_BUS.md>.
```

---

## 2. Role Playbooks & Anti-Patterns

### 2.1 Coordinator / Orchestrator

- **Core Duties:**
  1. Check `scripts/coordinator_lease.sh status` before acting; `claim --model <model> --runtime <runtime>` (or `AO_MODEL` / `AO_RUNTIME`) once per session and `renew` at each batch boundary / at least once per TTL (see `coordination-files.md` §4). Use `claim --takeover` only for a stale/dead lease — never against a live healthy Primary. Stand down or coordinate on the bus if replaced.
  2. Partition work into collision-free lanes before spawning writers or delegating to a Peer Model Cluster; scale QA to the review load so verification never queues.
  3. Keep turns short: delegate coding, deep reading, builds, and deploys; launch unblocked independent required slices immediately without inventing optional work.
  4. Route raw diffs, `file:line` / `status/evidence/<id>.log` paths, and command outputs directly to QA (never paraphrase evidence).
  5. Merge only after QA's own `QA APPROVE <branch>@<sha12>` matches `HEAD` and `verify_atomic_branch.sh` passes.
  6. Track spend when the runtime exposes usage numbers and warn near limits (see `model-routing-and-scaling.md` §5).
- **Primary Coordinator vs. Peer Model Cluster:**
  - **Primary Coordinator:** Holds `status/coordinator.lease` (`--model` + `--runtime`), owns cross-lane priority, merges to `main`, and user updates.
  - **Peer Model Cluster:** External runtime delegated an isolated lane; may manage internal subagents strictly inside its partitioned branch/file/worktree scope, returning concise `branch@SHA` `RESULT` entries + evidence paths. Never merges to `main` or claims `--takeover` while Primary is live.
- **Peer-Bus vs. Spawned-CLI Modes:**
  - **`peer-bus` (default with live peers):** Check `scripts/peer_msg.sh peers` first. Route briefs/results/QA requests via `peer_msg.sh` + `AGENT_BUS.md`; monitor with `scripts/overwatch_watch.sh --qa-req-timeout` and repeatable `--bus` / `--peer-comms`. **Never silently spawn external CLIs.**
  - **`spawned-cli` (explicit user opt-in only):** Spawn headless/sub-CLIs only when user-authorized. Briefs/verdicts still route via `peer_msg.sh` + `AGENT_BUS.md`, a spawned QA still posts its own `qa`-named verdict, and all bus entries/briefs/updates must be labeled `mode=spawned-cli`.
- **Peer Availability, Cutout Recovery & Timers:**
  - Monitor `scripts/peer_msg.sh peers` (`online`/`stale`/`offline`) and `overwatch_watch.sh --qa-req-timeout MIN` (`UNACKED:`, `LEASE stale:`).
  - On stall/`UNACKED:`/`stale`: send **at most one** bounded heartbeat (`STATUS` or `QA_REQ` follow-up). If still silent (`offline` or repeat timeout), reclaim the lane on the bus without discarding committed branch work, and **ask user confirmation before switching modes** (`peer-bus` -> `spawned-cli` or single-model fallback).
  - **Watchdog ordering:** Finish all bus/peer/lease writes *before* arming any wakeup or watchdog timer.
  - **Cross-bus & QA recipient checks:** Check sibling `AGENT_BUS.md` / `peer_comms.jsonl` across workspaces (or watch via repeatable `--bus` / `--peer-comms`). Address `QA_REQ` to a `qa`-containing recipient (e.g., `claude-qa-peer`, `qa-1`) to match `scripts/bus_append.sh:118` (`"qa"` required in `--from` for `QA APPROVE`/`QA HOLD`).
- **Anti-Patterns:** Overlapping writer files/branches; coding large patches inline; writing/paraphrasing/relaying QA verdicts; running QA-denied commands on QA's behalf; deferring independent slices or spawning speculative work; letting unverified branches pile up; ignoring/softening `QA HOLD`.

#### User-Facing Progress Reporting

Never go silent across phases or expect the user to read `AGENT_BUS.md` or raw subagent replies. Report at every batch/gate boundary in plain, self-contained language covering: (1) work done and tradeoffs, (2) QA catches (`QA HOLD`) and fixes, (3) verified test/check status, and (4) next steps or confirmations needed — **zero secrets and zero internal wire IDs** (`msg-...`, `task-...`, `QA_REQ`, `ACK`, `STATUS`).

| Quality | Example Progress Update | Why |
| --- | --- | --- |
| **Good** | *"Merged `feat/rate-limiter` (`a1b2c3d`) into `main` using Redis sorted sets to avoid fixed-window boundary bursts. Pre-merge QA flagged a missing `429 Retry-After` header and an unredacted test token; author fixed both (`pytest`: 18/18 passed). Next: starting metrics export on a new branch."* | Self-contained, explains tradeoffs, surfaces QA catches + verified results, omits wire IDs. |
| **Bad** | *"Sent `QA_REQ` `msg-1764552000-412` to `qa-1` (`task-9b2`), got `ACK`, updated #12; moving to step 3."* | Leaks internal IDs/wire labels; hides actual changes, tradeoffs, and checks. |

### 2.2 Research / Planner Agent (`research-agent`)

- **Core Duties:** Inspect read-only; cite observed paths, line ranges, symbols, SHAs, or outputs (label inferences explicitly); deliver plans with target files/commands, edge cases, failure modes, pre-execution backups, verification gates, and rollback steps.
- **Weakest-Link & Flip-Condition:** Separate *observed facts*, *assumptions*, and *missing evidence*. Assurance is bounded by the weakest unverified premise (never average passing checks into "ready")—name the single missing fact or condition that would flip the recommendation.
- **Anti-Patterns:** Mutating files/runtime state during exploration; reporting guessed behavior as fact; omitting verification gates or rollback steps.

### 2.3 Development / Author Agent (`dev-agent`)

- **Core Duties:** Work strictly inside the assigned atomic branch/worktree and file scope; write minimal cohesive diffs + happy/edge-case tests; run path-scoped checks during iteration and the full test suite + linters (`bash -n`/`shellcheck`) on the final HEAD for script/code diffs; never hardcode or log secrets; hand off branch, SHA, `git diff --stat`, and evidence path/output to `qa-agent`.
- **Anti-Patterns:** Out-of-scope refactors colliding with sibling lanes; merging to `main` without `QA APPROVE`; claiming tests pass after editing without re-running.

### 2.4 Deployment / Operations Agent (`deploy-agent`)

- **Core Duties:** Confirm pre-gate `QA APPROVE` on plan BEFORE mutating runtime state; create pre-change backups (`0600`/`0700` where sensitive); run `--dry-run` / `config --quiet` / syntax checks first; apply one atomic slice at a time with health/log/smoke checks; execute documented rollback immediately on stop-condition breach.
- **Anti-Patterns:** Untested live prod edits; skipping backups or targeted flags (`--no-deps`); logging `.env` files, tokens, or secrets.

### 2.5 Mandatory QA / Overwatch Agent (`qa-agent`)

- **Core Duties:**
  1. Read modified files, plans, and git diffs (`git diff`, `git log`, `git rev-parse`) to audit logic, edge cases, and posted test/ops evidence. Running tests, linters, builds, containers, or live probes is out of QA scope — if checks are missing/stale, issue `QA HOLD` directing the owning lane to run them.
  2. Zero-trust: never `APPROVE` from hearsay without observing the artifact or posted output; scan diffs/logs/coordination files for leaked secrets.
  3. Post verdict bound to branch HEAD or plan digest (`plan:<file>@<sha256-12>`) from the branch checkout:
     ```bash
     scripts/bus_append.sh --from qa-1 --model <qa-model> --to coordinator,dev-1 --type "QA APPROVE" \
       --subject "parser error handling" --ref auto <<'EOF'
     - Verified dev-1 posted `pytest tests/parser` output (31 passed on HEAD)
     - Checked src/parser.py:40-72 (empty input path handled)
     EOF
     ```
     **`QA APPROVE`** must cite observed evidence (`file:line` + posted checks), not just `QA HOLD`. **`QA HOLD`** numbers blockers `B1..Bn` with `file:line`/log citations and checkable fix criteria. Any later commit or plan edit requires a fresh audit.
  4. For live deploys, react to `overwatch_watch.sh` events (`BUS:`, `SECRET?`, `CHECK-FAIL`) rather than assuming continuous background watching.
  5. If a command is denied, state the denial in the verdict and verify from posted evidence — never work around a permission denial.
- **Anti-Patterns:** Editing code or restarting services directly; running tests/builds/probes instead of issuing `QA HOLD`; rubber-stamping without observed evidence; approving via coordinator message instead of a ref-bound bus entry.

### 2.6 Optional Docs Role (`docs-agent`)

Use during multi-phase ops or concurrent multi-branch sprints to fold `docs_delta` entries from Facts Fences (`PHASE_PROGRESS.md`) into `HANDOFF.md`, runbooks, and schema docs at phase boundaries without blocking `dev-agent`/`deploy-agent` lanes.

### 2.7 Cross-Model QA Rule & Verdict Rigor

- **Cross-Model QA:** With >= 2 model families/providers, Model A authors/deploys and Model B runs **one** read-only QA audit (`verify_atomic_branch.sh --require-cross-model-qa --author-model <model>`). Avoid redundant same-model + cross-model double-QA on routine commits; reserve dual-model QA for high-blast-radius irreversible cutovers. When constrained or quota-exhausted, fall back to independent read-only QA on a single model (never skip QA).
- **Verdict Rigor:** Number `QA HOLD`/`VETO` defects `B1..Bn` with `file:line` + checkable fix criteria; cite observed evidence + `<branch>@<sha12>` or `plan:<file>@<sha256-12>` on `QA APPROVE` too; apply **Weakest-Link & Flip-Condition** (separate *observed facts*, *assumptions*, *missing evidence*; verdict is bounded by the weakest unverified premise (never averaged) and names the single missing fact that would flip it). Plan edits invalidate pre-gate approvals.

### 2.8 Escalation Ladder (`HOLD` / `VETO` / `REDIRECT`)

| Signal | Authorized Emitter | Mandatory Effect |
| --- | --- | --- |
| **`HOLD`** | `qa-agent` only | Finish current atomic step, **start nothing new**, remediate `B1..Bn` before advancing/merging. |
| **`VETO`** | `qa-agent` only | **Stop immediately** on active safety/mistarget/integrity hazard; leave/run armed rollback and emit a Facts Fence. |
| **`REDIRECT`** | Coordinator only | Supersede active lane brief when scope/ownership/priorities change (`peer_msg.sh --type REDIRECT` or native message). |

---

## 3. Role-Specific Mandatory QA Audit Checklists

### 3.1 Plan / Research Audit (Before Execution)
- [ ] File paths, versions, digests, and APIs verified or marked inferred.
- [ ] File/host ownership non-overlapping with concurrent lanes; race/ordering dependencies addressed.
- [ ] Pre-change backups (`0600`/`0700` if sensitive), exact rollback commands, and pass/fail gates present.

### 3.2 Code / Diff Audit (Before Merge)
- [ ] `git diff` stays inside assigned atomic slice/branch; boundary/error cases handled without hidden duplication.
- [ ] Checks ran *after the final edit* without skipped/relaxed assertions: path-scoped gates for docs-only diffs (`check_skill_refs.sh` + `verify_atomic_branch.sh --pre-qa --quiet`, which exits `3` on `[PRE-QA PASS]` and is **NOT a merge gate**), and the full test suite + linters (`bash -n`/`shellcheck`) on final HEAD for any script/code diff (plus `./install.sh --check-build` if `agents/*.md` changed).
- [ ] Verdict ref matches `git rev-parse --short=12 HEAD`; zero staged/committed secrets; `HANDOFF.md`/docs synced if behavior/flags changed.

### 3.3 Operations / Deploy Audit (Pre-Deploy & Post-Deploy)
- [ ] **Pre-deploy:** Non-empty backup exists with restrictive permissions; dry-run/syntax check passed.
- [ ] **Rollout & post-deploy:** `overwatch_watch.sh` `--check` probes ran, all `CHECK-FAIL`/`SECRET?` events inspected, target healthy, unrelated services undisturbed, zero new log regressions, zero leaked secrets.

---

## 4. QA Permissions Recipe (Enforce Read-Only)

Do not rely on prompts alone—enforce read-only via runtime controls:
- **Tool lists & shell allowlists:** Omit edit/write/notebook-edit tools from `qa-agent` and `research-agent`; allowlist only local git inspection and bus verdict posting (`git diff`, `git log`, `git status`, `git rev-parse`, `bus_append.sh`), leaving everything else to prompt/deny.
- **Denials are final:** QA states the denied command and verifies from author/ops evidence; the Coordinator must never run denied commands on QA's behalf (ask the owning lane for evidence or ask the user for permission).

---

## 5. Adapter Reference (Per Tool)

Sections 1–4 apply to every runtime. Portable `agents/*.md` prompts use Antigravity frontmatter (`subagent: true`, `mainAgent: false`, `tools: [...]`) with tool-neutral Markdown instructions.

| Role File | Scope | Antigravity (`agents/*.md`) | Claude Code (`~/.claude/agents/*.md`) | Codex / Gemini CLI / Cursor |
| --- | --- | --- | --- | --- |
| `agents/qa-agent.md` | Read-only + inspect shell + web | `tools: [read_file, run_command, search_web]` | `tools: Read, Glob, Grep, Bash, WebSearch, WebFetch` | Inline prompt in `AGENTS.md` / `.mdc` |
| `agents/research-agent.md` | Read-only + inspect shell + web | `tools: [read_file, run_command, search_web]` | `tools: Read, Glob, Grep, Bash, WebSearch, WebFetch` | Inline prompt in `AGENTS.md` / `.mdc` |
| `agents/dev-agent.md` | Read/edit/write/shell/task/web | `tools: [read_file, edit_file, write_file, run_command, manage_task, search_web]` | `tools: Read, Glob, Grep, Edit, MultiEdit, Write, Bash, WebSearch, WebFetch` | Inline prompt in `AGENTS.md` / `.mdc` |
| `agents/deploy-agent.md` | Read/edit/write/shell/task/web | `tools: [read_file, edit_file, write_file, run_command, manage_task, search_web]` | `tools: Read, Glob, Grep, Edit, MultiEdit, Write, Bash, WebSearch, WebFetch` | Inline prompt in `AGENTS.md` / `.mdc` |

- **Installer mappings:**
  - **Antigravity:** Installs `plugin.json`, `skills/`, and `dist/antigravity/agents/*.md`. Omitting `tools:` falls back to a 5-tool default lacking `run_command`, `edit_file`, `write_file`, and `manage_task` (confirmed via `GetAllPlugins` / `migrate-agent-settings/SKILL.md`), so generated agents emit explicit `tools:` lists (dropping `edit_file`/`write_file` on QA/research) plus `send_message`.
  - **Claude Code:** Maps `tools:` as above, strips `subagent`/`mainAgent`/`manage_task`, maps `manage_task` -> `TodoWrite`, and drops write tools on QA/research. Example `.claude/settings.json` QA allowlist: `Bash(git diff:*)`, `Bash(git log:*)`, `Bash(git status:*)`, `Bash(git rev-parse:*)`, `Bash(*bus_append.sh:*)`.
  - **Codex / Gemini CLI / Cursor:** Installs `skills/agent-overwatch/` into `.agents/skills/` + `.codex/agents/*.toml`, Gemini commands + `GEMINI.md`, or `.cursor/rules/agent-overwatch.mdc`.
- **Install options** (from https://github.com/llathrop/agent-overwatch root):
  - `./install.sh` copies files into the chosen runtime's folders (recommended for Antigravity, since its scanner skips symlinks).
  - `./install.sh --link` symlinks instead for runtimes that follow symlinks (documented for Codex; **skipped by Antigravity**, and **unverified for Claude Code skill dirs**).
  - `./install.sh --uninstall` removes installed files.
  - Claude Code native plugin: `/plugin marketplace add llathrop/agent-overwatch`, then install the `agent-overwatch` plugin from that marketplace.
