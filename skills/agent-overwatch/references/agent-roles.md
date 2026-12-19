# Agent Roles, Brief Templates & QA Checklists

Detailed execution playbooks, handoff contracts, and mandatory QA verification gates for all five roles in `agent-overwatch`.

---

## 1. Self-Contained Brief Template

A freshly spawned worker sees only what is inside its brief and the files it reads. Never omit ownership, constraints, or "done" checks.

```markdown
Role: <research-agent | dev-agent | deploy-agent | qa-agent>
Branch / Worktree: <e.g., feat/add-rate-limiter at ../wt-rate-limiter, or read-only>
Goal: <one sentence describing the exact outcome>
Owned Scope (may touch):
- <exact files, directories, services, or investigation questions>
Off-Limits (must NOT touch):
- <sibling files, main branch, prod hosts, other agents' worktrees>
Known Inputs & References:
- <paths, commit SHAs, board message IDs, issue numbers>
Verification / Done Criteria:
- <exact tests, linters, dry-runs, or read-only checks to run>
Next Handoff:
- Report diff/results + verification output to <qa-agent / coordinator> via <native channel or AGENT_BUS.md>.
```

---

## 2. Role Playbooks & Anti-Patterns

### 2.1 Coordinator / Orchestrator

- **Core Duties:**
  1. Run `scripts/coordinator_lease.sh status` before acting; `claim --model <model> --runtime <runtime>` (or `AO_MODEL` / `AO_RUNTIME`; `claim --takeover` only for a stale/dead lease — never `--takeover` a live healthy Primary Coordinator) and `renew` while active. If the lease shows you were replaced, stand down or coordinate on the bus.
  2. Partition work into collision-free lanes before spawning writers or delegating to a Peer Model Cluster.
  3. Scale QA to the review load so verification doesn't queue.
  4. Keep turns short: delegate coding, deep reading, builds, and deploys; avoid becoming a serial bottleneck.
  5. Don't wait to do something that must be done in the project. If a lane is busy and another required slice doesn't depend on it, start that slice now with a separate agent. Don't invent optional work to fill the wait.
  6. Route raw diffs, exact paths, and test outputs directly to QA (never paraphrase away evidence).
  7. Merge only after QA's own `QA APPROVE <branch>@<sha12>` matches the branch HEAD and `verify_atomic_branch.sh` passes.
  8. Track usage when the runtime reports it and warn the user near limits (see `model-routing-and-scaling.md` section 5).
- **Primary Coordinator vs. Peer Model Cluster:**
  - **Primary Coordinator:** Single session holding `status/coordinator.lease` (`--model` + `--runtime`), owning cross-lane prioritization, merges to `main`, and user updates.
  - **Peer Model Cluster:** An external model runtime delegated an isolated lane may spawn and manage its own internal subagents strictly inside its partitioned file/branch/worktree scope, then hand off concise `branch@SHA` `RESULT` entries + raw verification paths to the Primary Coordinator and QA. Peer clusters never merge to `main` or claim `--takeover` while Primary is live.
- **Peer-Bus vs. Spawned-CLI Cross-Model Modes:**
  - **`peer-bus` (default when live external peer sessions exist):** Check live availability with `scripts/peer_msg.sh peers` before routing cross-model work. Post briefs, results, and QA requests to `AGENT_BUS.md` + `scripts/peer_msg.sh`, watch with `scripts/overwatch_watch.sh --qa-req-timeout` and repeatable `--bus` / `--peer-comms`, and wait for the live peer. **Never silently spawn external CLIs** behind the user's back.
  - **`spawned-cli` (explicit user opt-in only):** Spawn headless or sub-CLI workers/reviewers only when the user explicitly requests or authorizes it. Briefs and verdicts still route through `scripts/peer_msg.sh` + `AGENT_BUS.md`, and any spawned QA reviewer still posts its own `qa`-named verdict on the bus. Label all bus entries, briefs, and user updates explicitly as `mode=spawned-cli` — never conflate `spawned-cli` runs with `peer-bus` peers.
- **Peer Availability & Cutout Recovery:**
  - Monitor peer health via `scripts/peer_msg.sh peers` (`online`/`stale`/`offline`) and `scripts/overwatch_watch.sh --qa-req-timeout MIN` (`UNACKED:` + `LEASE stale:` alerts).
  - If a live peer stalls or triggers `UNACKED:` / `stale`: send **at most one** bounded heartbeat ping (`STATUS` or `QA_REQ` follow-up). If the peer remains silent (`offline` or repeated timeout), cleanly reclaim the lane (record reclamation on the bus without discarding committed branch work) and **ask explicit user confirmation before switching modes** (e.g., `peer-bus` -> `spawned-cli` or single-model fallback).
  - **Watchdog timer ordering:** Finish all bus and peer setup writes (`AGENT_BUS.md`, `peer_msg.sh`, `coordinator_lease.sh`) *before* arming any wakeup or watchdog timer, so post-setup writes cannot race with timer wakeups.
- **Cross-Bus Peer Checks:** When coordinating across multiple repositories or sibling workspaces, check sibling `AGENT_BUS.md` / `peer_comms.jsonl` files (or watch them together via repeatable `--bus` and `--peer-comms`) so unanswered peer questions are caught and answered promptly.
- **QA Recipient Identity Rule:** When sending `QA_REQ` via `scripts/peer_msg.sh`, address a `qa`-containing recipient ID (e.g., `claude-qa-peer`, `qa-1`). This aligns with `scripts/bus_append.sh:118`, which enforces `"qa"` in `--from` for `QA APPROVE` and `QA HOLD` verdicts, preventing identity mismatches when QA posts its verdict.
- **Anti-Patterns:**
  - Two writers assigned to overlapping files or the same branch/worktree.
  - Implementing large patches inline while workers wait on you.
  - Writing, paraphrasing, or relaying a QA verdict ("QA says it's fine") instead of letting QA post its own.
  - Running a command QA was denied, on QA's behalf.
  - Deferring a required, independent slice until the current lane finishes; or, the opposite, spawning speculative work nobody asked for.
  - Letting an unverified branch pile up across multiple milestones.
  - Ignoring or softening a `QA HOLD`.

#### User-Facing Progress Reporting

The Coordinator bridges parallel agent execution and the human user. Never go silent through multiple phases or expect the user to read `AGENT_BUS.md`, swarm boards, or raw subagent replies.

- **Report at every batch/gate boundary** in self-contained plain language written with enough context so a reader who has not followed prior turns understands immediately.
- **Focus on outcomes, not choreography:** Cover (1) work done and why choices/tradeoffs were made, (2) anything `qa-agent` flagged (`QA HOLD` / hygiene catch) and how it was fixed, (3) verified test/check status, and (4) next steps or user confirmations needed.
- **Ban internal wire noise from user updates:** Never include raw internal message IDs (`msg-...`), task IDs (`task-...`), or internal wire labels (`QA_REQ`, `ACK`, `STATUS`) in routine user-facing updates.
- **Keep it concise and secret-free:** Summarize outcomes without pasting raw terminal walls or credentials.

| Quality | Example Progress Update | Why It Works / Fails |
| --- | --- | --- |
| **Good (Self-Contained)** | *"Merged `feat/rate-limiter` (`a1b2c3d`) into `main`. Added sliding-window throttling backed by Redis sorted sets instead of a fixed counter to avoid boundary bursts on API login endpoints. During pre-merge QA, the reviewer flagged a missing `429 Retry-After` header and a test fixture using an unredacted token string; the author added the header check and replaced the fixture (`pytest`: 18/18 passed). Next: starting metrics export on a separate branch while evaluating cache eviction."* | Self-contained for any reader, explains context and tradeoff, surfaces QA catches and exact fixes, reports verified tests, and omits internal IDs/wire labels. |
| **Bad (Opaque / Wire-Leaking)** | *"Sent `QA_REQ` `msg-1764552000-412` to `qa-1` (`task-9b2`), got `ACK`, updated #12/#14 on the board; moving to step 3."* *(or saying nothing until 6 branches finish)* | Leaks raw `msg-...`/task IDs and internal `QA_REQ`/`ACK` choreography, lacks plain-language context for newcomers, and hides what actually changed or passed. |

### 2.2 Research / Planner Agent (`research-agent`)

- **Core Duties:**
  1. Inspect code, configs, docs, dependencies, and logs in read-only mode.
  2. Cite exact file paths, line ranges, symbol names, commit SHAs, or command outputs directly observed. Clearly label any inference as inferred.
  3. Deliver actionable plans containing: target files/commands, edge cases, failure modes, pre-execution backups (if operational), verification gates, and rollback instructions.
  4. **Weakest-Link & Flip-Condition:** Distinguish *observed facts*, *assumptions*, and *missing evidence*. Plan assurance is bounded by the weakest unverified premise (never average passing checks into "ready")—explicitly name the single missing fact or unverified condition that would flip the recommendation.
- **Anti-Patterns:**
  - Editing source/config files or mutating runtime environments during exploration.
  - Reporting unverified APIs, assumed package versions, or guessed file contents as fact.
  - Shipping plans without concrete verification gates or rollback steps.

### 2.3 Development / Author Agent (`dev-agent`)

- **Core Duties:**
  1. Work exclusively inside the assigned atomic branch and file scope (or dedicated `git worktree`).
  2. Write minimal, cohesive diffs plus tests covering happy path and failure/edge cases.
  3. Run unit/integration tests, linters, and formatting locally after the final edit.
  4. Never hardcode or log secrets, tokens, keys, or personal credentials.
  5. Hand off branch name, commit SHA, `git diff --stat`, and exact test output to `qa-agent`.
- **Anti-Patterns:**
  - Opportunistic refactoring outside assigned files that collides with parallel workers.
  - Merging directly into `main` without `QA APPROVE`.
  - Claiming tests pass after editing a file without re-running tests.

### 2.4 Deployment / Operations Agent (`deploy-agent`)

- **Core Duties:**
  1. Confirm `qa-agent` approved the rollout plan BEFORE changing runtime state.
  2. Snapshot/backup current config, schema, or binary versions with verified permissions (`0600`/`0700` for sensitive backups).
  3. Run `--dry-run` / `config --quiet` / syntax validation before applying.
  4. Apply one atomic rollout slice at a time; run health checks, log checks, and smoke tests.
  5. Keep an explicit stop-condition rule: if health degrades or invariants fail, execute documented rollback immediately.
- **Anti-Patterns:**
  - Improvising untested config edits directly on a production host during a rollout.
  - Skipping pre-change backups or forgetting `--no-deps` / targeted flags when updating one service.
  - Printing environment files, tokens, or connection secrets into terminal logs or bus messages.

### 2.5 Mandatory QA / Overwatch Agent (`qa-agent`)

- **Core Duties:**
  1. Read modified files, plans, and local git diffs (`git diff`, `git log`, `git rev-parse`) to audit logic, architecture, edge cases, and the test/verification outputs posted by `dev-agent` and `deploy-agent`. Running test suites, linters, builds, Docker containers, or live probes is out of QA scope — if checks are missing or stale, issue `QA HOLD` directing the owning lane to run them and post output.
  2. Maintain zero-trust: never mark `APPROVE` from someone else's summary without observing the artifact or command output directly.
  3. Scan diffs, logs, and coordination artifacts for accidentally leaked secrets or credentials.
  4. Post its own verdict, bound to the exact commit (or plan digest), from the branch's checkout:
     ```bash
     scripts/bus_append.sh --from qa-1 --model <qa-model> --to coordinator,dev-1 --type "QA APPROVE" \
       --subject "parser error handling" --ref auto <<'EOF'
     - Verified dev-1 posted `pytest tests/parser` output (31 passed on HEAD)
     - Checked src/parser.py:40-72 (empty input path handled)
     EOF
     ```
     `--ref auto` records `<branch>@<sha12>`. Pre-gate plan/deploy audits bind to `plan:<file>@<sha256-12>`. **`QA APPROVE`** MUST cite observed evidence (files/lines checked + posted check results), not just **`QA HOLD`**. **`QA HOLD`** uses numbered blockers (`B1`, `B2`...) with `file:line`/log citations and checkable fix criteria. Any later commit or plan edit needs a fresh review.
  5. For live deploys, react to `scripts/overwatch_watch.sh` events (`BUS:`, `SECRET?`, `CHECK-FAIL`) instead of assuming it can watch continuously; a subagent's turn ends.
  6. If a command is denied, say so in the verdict and verify from the evidence others posted. Never work around a permission denial.
- **Anti-Patterns:**
  - Editing code, fixing typos, or restarting services directly (creates race conditions and hides systemic author/ops errors).
  - Running test suites, linters, builds, Docker containers, or live host probes yourself instead of directing `dev-agent` or `deploy-agent` via `QA HOLD`.
  - Rubber-stamping an unrun test suite or partial diff, or issuing `QA APPROVE` without citing observed evidence.
  - Approving by message to the coordinator instead of a ref-bound bus entry.

### 2.6 Optional Docs Role (`docs-agent`)

- **When to use:** Multi-phase operations or concurrent multi-branch sprints where documentation would otherwise drift behind runtime state.
- **Core Duties:** Fold `docs_delta` entries from Facts Fences (`PHASE_PROGRESS.md`) into `HANDOFF.md`, runbooks, and schema docs at phase boundaries so documentation stays synchronized without blocking active `dev-agent` or `deploy-agent` lanes.

### 2.7 Cross-Model QA Rule & Verdict Rigor

- **Cross-Model QA Rule:** When >= 2 distinct model families/providers are available, Model A authors or deploys and Model B runs **one** independent read-only QA audit (`verify_atomic_branch.sh --require-cross-model-qa --author-model <model>`). Do not pay for redundant same-model + cross-model double-QA on routine commits; reserve dual-model QA for high-blast-radius irreversible production cutovers.
- **Single-Model Fallback:** When only a single model is available, or secondary model quotas are exhausted, fall back cleanly to independent read-only QA on that model (strictly separated author vs QA instances) — never block or skip QA.
- **Verdict Rigor:**
  - **Numbered blockers:** Every `QA HOLD` or `VETO` numbers defects `B1`, `B2`, ... with exact `file:line` (or log line) and a concrete, checkable fix criterion.
  - **Evidence on PASS as well as FAIL:** Every `QA APPROVE` cites the exact reviewed files/lines, posted command outputs, and ref (`<branch>@<sha12>` or `plan:<file>@<sha256-12>`).
  - **Weakest-Link & Flip-Condition:** Distinguish *observed facts*, *assumptions*, and *missing evidence*; assurance is bounded by the weakest unverified premise (never average passing checks into "done"). Explicitly name the single missing fact or unverified condition that would flip the verdict.
  - **Plan-bound pre-gates:** Pre-execution and pre-deploy approvals bind to `plan:<file>@<sha256-12>`; modifying the plan invalidates the pre-gate verdict.

### 2.8 Escalation Ladder (`HOLD` / `VETO` / `REDIRECT`)

| Signal | Authorized Emitter | Mandatory Effect |
| --- | --- | --- |
| **`HOLD`** | `qa-agent` only | Finish the current atomic step, **start nothing new**, and remediate numbered blockers `B1..Bn` before advancing or merging. |
| **`VETO`** | `qa-agent` only | **Stop immediately** on active safety/mistarget/integrity hazard; leave the armed rollback in place (or execute rollback per contract) and emit a Facts Fence describing live state. |
| **`REDIRECT`** | Coordinator only | Supersede an active lane's brief when scope, target ownership, or priorities change (`scripts/peer_msg.sh --type REDIRECT` or native messaging). |

---

## 3. Role-Specific Mandatory QA Audit Checklists

### 3.1 Plan / Research Audit (Before Execution)

- [ ] Every claimed file path, dependency version, digest, or API behavior is verified or explicitly marked inferred.
- [ ] File/host ownership is non-overlapping with concurrent lanes.
- [ ] Failure modes, race conditions, and ordering dependencies are addressed.
- [ ] Pre-change backup commands (with safe permissions) and exact rollback commands are present.
- [ ] Concrete pass/fail verification gates exist (dry-run, config check, smoke probe).

### 3.2 Code / Diff Audit (Before Merge)

- [ ] `git diff` stays strictly inside the assigned atomic slice and branch.
- [ ] Logic handles boundary/error cases cleanly without hidden duplication.
- [ ] Automated tests and linters ran *after the final edit* and passed without skipped/relaxed assertions.
- [ ] The verdict ref matches the branch HEAD being reviewed (`git rev-parse --short=12 HEAD`).
- [ ] No hardcoded secrets, tokens, private keys, or sensitive `.env` files are staged or committed.
- [ ] Docs/`HANDOFF.md` reflect any changed behavior, flags, or setup steps.

### 3.3 Operations / Deploy Audit (Pre-Deploy & Post-Deploy)

- [ ] **Pre-deploy:** Backup artifact exists, is non-empty, and uses restrictive permissions where sensitive; dry-run/syntax check passed.
- [ ] **During rollout:** `overwatch_watch.sh` runs with the agreed `--check` health commands, and every `CHECK-FAIL` / `SECRET?` event was looked at.
- [ ] **Post-deploy:** Target service/release reports healthy status; unrelated services remain undisturbed; error logs show zero new regressions.
- [ ] **Secret hygiene:** Rollout output, status snapshots, and bus logs contain zero secret values.

---

## 4. QA Permissions Recipe (Enforce Read-Only)

A prompt that says "read-only" is enforced only by the model following it. Use the runtime's own controls as well:

- **Tool lists:** give the QA and research agents a tool set with no edit, write or notebook-edit tools (read, search, and a minimal inspection shell only). Because a shell can still write, restrict your runtime's permission allowlist to local git inspection and bus verdict posting (`git diff`, `git log`, `git status`, `git rev-parse`, `bus_append.sh`), and leave everything else to prompt or deny. Running tests and live probes belongs to `dev-agent` and `deploy-agent`, not QA. The adapter reference below shows the per-tool syntax.
- **Other controls:** sandbox or approval modes, per-agent tool lists, command allowlists.
- **When QA is denied:** QA states which command was denied and verifies from the evidence that authors or deployers posted (command plus output, `file:line`). It never works around the denial with another tool or path.
- **The coordinator** must not run denied commands on QA's behalf. If the evidence is not enough, ask the owning lane to post it, or ask the user to grant the permission.

---

## 5. Adapter reference (per tool)

This section is tool-specific and optional. The role logic in sections 1 to 4 applies to any runtime. The subagent definitions under `agents/*.md` use Antigravity's native plugin frontmatter (`subagent: true`, `mainAgent: false`, `tools: [...]`) alongside **tool-neutral system prompt instructions** in the Markdown body so any installer or runtime can adapt the frontmatter cleanly without rewriting the role logic.

| Portable Role File | Capability Scope | Antigravity Native (`agents/*.md`) | Claude Code (`~/.claude/agents/*.md`) | Codex / Gemini CLI / Cursor |
| --- | --- | --- | --- | --- |
| `agents/qa-agent.md` | Read-only + read-only verification shell + web | `tools: [read_file, run_command, search_web]` | `tools: Read, Glob, Grep, Bash, WebSearch, WebFetch` | Inline role prompt in `AGENTS.md` / `.mdc` rules |
| `agents/research-agent.md` | Read-only + inspection shell + web | `tools: [read_file, run_command, search_web]` | `tools: Read, Glob, Grep, Bash, WebSearch, WebFetch` | Inline role prompt in `AGENTS.md` / `.mdc` rules |
| `agents/dev-agent.md` | Full read/edit/write/shell/task/web | `tools: [read_file, edit_file, write_file, run_command, manage_task, search_web]` | `tools: Read, Glob, Grep, Edit, MultiEdit, Write, Bash, WebSearch, WebFetch` | Inline role prompt in `AGENTS.md` / `.mdc` rules |
| `agents/deploy-agent.md` | Full read/edit/write/shell/task/web | `tools: [read_file, edit_file, write_file, run_command, manage_task, search_web]` | `tools: Read, Glob, Grep, Edit, MultiEdit, Write, Bash, WebSearch, WebFetch` | Inline role prompt in `AGENTS.md` / `.mdc` rules |

**Installer Mapping Rules:**
1. **Antigravity:** Installs `plugin.json`, `skills/`, and generated `dist/antigravity/agents/*.md`. Live `GetAllPlugins` checks and built-in `migrate-agent-settings/SKILL.md` confirmed that omitting `tools:` falls back to a 5-tool default lacking `run_command`, `edit_file`, `write_file`, and `manage_task`, while native YAML `tools:` lists grant those exact tools plus `send_message`. Generated Antigravity agents emit explicit `tools:` lists and drop `edit_file`/`write_file` from read-only roles (`qa-agent`, `research-agent`).
2. **Claude Code:** Translates `tools:` entries using the mapping above, strips Antigravity-specific keys (`subagent`, `mainAgent`, `manage_task`), maps `manage_task` to `TodoWrite`, and strips write tools from `qa-agent` and `research-agent`.
3. **Codex / Gemini CLI / Cursor:** Installs `skills/agent-overwatch/` into Codex's `.agents/skills/` (with standalone `.codex/agents/*.toml` role configs), Gemini commands + `GEMINI.md`, or `.cursor/rules/agent-overwatch.mdc`.

**Install options** (from the repository root of https://github.com/llathrop/agent-overwatch):
- `./install.sh` copies the skill and generated agent files into the chosen runtime's folders (recommended for Antigravity, because Antigravity's customization scanner skips symlinks).
- `./install.sh --link` symlinks the skill folder and generated agents instead for runtimes that follow symlinks (documented for Codex; **skipped by Antigravity**, and unverified for Claude Code skill dirs — prefer Claude's marketplace plugin install).
- `./install.sh --uninstall` removes what the installer placed.
- Claude Code can also install it as a native plugin: `/plugin marketplace add llathrop/agent-overwatch`, then install the `agent-overwatch` plugin from that marketplace (see the repository README for the exact names).

---

**Claude Code QA permissions example:** the installer generates `tools: Read, Glob, Grep, Bash, WebSearch, WebFetch` for QA and research agents (no `Edit`, `MultiEdit`, `Write` or `NotebookEdit`). Allowlist only local git inspection and bus verdict posting in `.claude/settings.json`, for example `Bash(git diff:*)`, `Bash(git log:*)`, `Bash(git status:*)`, `Bash(git rev-parse:*)`, and `Bash(*bus_append.sh:*)`.
