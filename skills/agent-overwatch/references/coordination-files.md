# Coordination Files, Two-Plane Comms & Built-In Supersession

Standards for `HANDOFF.md`, `status/peer_comms.jsonl`, `AGENT_BUS.md`, `status/evidence/`, the coordinator lease, built-in tool supersession, optional `requires.txt` / handoff registry, and monorepo scoping.

---

## 1. Built-In Tool Supersession & Two-Plane Comms

Always prefer the host runtime's native coordination primitives over file polling when both exist. When crossing runtime boundaries, CLI sessions, or sandbox barriers, split coordination into **two planes** to keep token cost low and audit trails clean:

| Plane | Mechanism | Purpose | Token / Size Profile |
| --- | --- | --- | --- |
| **Control Plane** | Native messaging (`send_message` / swarm board) **or** `scripts/peer_msg.sh` (`status/peer_comms.jsonl` / `--tmp`) | Fast turn-to-turn wakes, claims, acks, escalations (`HOLD`/`VETO`/`REDIRECT`) | 1-line compact JSONL (`--compact`); cheap to poll |
| **Audit Plane** | `AGENT_BUS.md` (`scripts/bus_append.sh`) + `status/evidence/<id>.log` | Durable local verdicts (`QA APPROVE`/`HOLD`), `verify_atomic_branch.sh` ledger, raw command logs | Read/linked on demand (`--evidence PATH`) |

| Environment | Live Control Plane | `AGENT_BUS.md` Audit Role | `HANDOFF.md` Role |
| --- | --- | --- | --- |
| **Swarm message board / Native Parent-Subagent Messaging** | **Superseded by** native board / `send_message` for same-runtime traffic | Optional for verdict ledger (`verify_atomic_branch.sh`) & cross-session history | Maintained at milestones/handoffs |
| **Cross-Runtime / Peer Model Cluster / Sandbox Barrier** | **`scripts/peer_msg.sh`** (`status/peer_comms.jsonl`, or `--tmp` `0700`/`0600` fallback) | Durable `RESULT` & `QA APPROVE`/`HOLD` verdicts | Maintained at milestones/handoffs |
| **Plain CLI / Multi-Session** | `scripts/peer_msg.sh` and/or `AGENT_BUS.md` | **Primary append-only verdict/audit bus** | **Required living state file** |

**Rule:** Never duplicate every native board post or `peer_msg.sh` wake into `AGENT_BUS.md`. Keep large test/deploy logs in `status/evidence/<id>.log` and pass `--evidence PATH` instead of pasting raw terminal walls into messages.

### 1.1 `scripts/peer_msg.sh` (Compact JSONL Control Plane)

Bridges runtime/sandbox barriers when native messaging cannot cross between tools or peer model clusters:

```bash
# Send a compact 1-line control-plane message (default: <repo>/status/peer_comms.jsonl)
scripts/peer_msg.sh send --from dev-1 --to qa-1,coordinator --type QA_REQ \
  --summary "feat/auth ready for cross-model QA" --model gemini-flash \
  --ref feat/auth@1a2b3c4d5e6f --evidence status/evidence/dev-1-tests.log [--repo DIR]

# Use --tmp when workspace paths are sandboxed (/tmp/agent-overwatch/<uid>-<repo-hash>/peer_comms.jsonl, 0700/0600)
scripts/peer_msg.sh send --from qa-1 --to coordinator --type QA_VERDICT \
  --summary "QA APPROVE feat/auth@1a2b3c4d5e6f" --tmp

# Read compactly (never scan full AGENT_BUS.md for wakes; --to/--type or --to-filter/--type-filter)
scripts/peer_msg.sh read [--file PATH | --tmp] [--repo DIR] [--since ID] [--tail N] [--to ROLE] [--type TYPE] [--compact]

# Rotate old entries while keeping the newest N lines (default: 200)
scripts/peer_msg.sh rotate [--file PATH | --tmp] [--repo DIR] [--keep N]
```

Supported `--type` values: `BRIEF`, `CLAIM`, `STATUS`, `RESULT`, `QA_REQ`, `QA_VERDICT`, `ACK`, `HANDOFF`, `HOLD`, `VETO`, `REDIRECT`. Uses `python3` with a self-contained POSIX `awk` JSON parser fallback; `--tmp` enforces strict owner and `0700`/`0600` checks (refusing symlinks or group/world access); locking separates `${FILE}.flock` (never unlinked) from the `O_EXCL` fallback `${FILE}.excl.lock`.

---

## 2. `HANDOFF.md` Schema (Living Single Source of Truth)

`HANDOFF.md` lets any newly spawned agent or next-day human session orient in under 60 seconds without reading the entire commit history.

```markdown
# HANDOFF — <Project or Service Name>

## 1. System / Architecture Summary
- Stack, runtime hosts/environments, entry points, key constraints.
- (If root of a multi-project workspace, link to child `HANDOFF.md` files here.)

## 2. Current State (as of YYYY-MM-DD HH:MM UTC)
- **Coordinator:** `<session id>` (lease in `status/coordinator.lease`)
- **Active branch(es):** `<branch>` (status: in progress / awaiting QA / merged)
- **Recently completed:** Short bullet list with commit SHAs / PR numbers.
- **Known blockers or risks:** Clear owner and mitigation.

## 3. Ordered Next Steps
1. Next atomic task + target branch + assigned role.
2. Subsequent task(s).

## 4. Subprojects (if applicable)
- `<service-a>/HANDOFF.md` — concise one-line status
- `<service-b>/HANDOFF.md` — concise one-line status
```

**Maintenance Rules:**
- Update `HANDOFF.md` when starting/completing a milestone, changing branches, or shifting priorities, not on every trivial tool call.
- Assign update ownership cleanly (usually the Coordinator or Lead) so parallel agents do not overwrite each other's `HANDOFF.md` edits.
- **Size caps:** keep each non-table line or pipe-delimited table cell at 200 characters or fewer and the whole file around 150 lines (`verify_atomic_branch.sh --check-handoff` — auto-run when `HANDOFF.md` is in diff — WARNs `> 150` lines and FAILs `> 160` lines or any line/cell `> 200` chars). History, evidence, and long explanations go to the bus/evidence logs, and `HANDOFF.md` points at them.
- **Rate-limit pauses:** when a session pauses on a 429 or usage limit, it records running lanes, branch@SHA, pending verdicts, and the next step here so another session can resume.
- **No circular handoff branches:** Update `HANDOFF.md` inside the work branch before QA review (or as the final step of a parallel batch), writing the entry as delivered or merge-pending without hardcoding `main`'s future merge SHA (`git log -1` provides `HEAD`). Never cut a separate branch just to record that a merge succeeded. Any minor post-merge bookkeeping edit to `HANDOFF.md` between a merge and the next real task may remain uncommitted until the next work branch, since no new functional work occurred and resuming agents do not need a commit solely to confirm the merge succeeded.

---

## 3. `AGENT_BUS.md` & `QA_BUS.md` Schemas

### 3.1 Atomic Append Rule (Concurrency Safety)

Parallel agents **MUST NEVER** update `AGENT_BUS.md` or `QA_BUS.md` via full-file rewrite or read-then-patch edits, because concurrent writers will silently clobber earlier entries. Always:

1. Read the last ~20 lines first to check current state.
2. Append with `scripts/bus_append.sh`. It stamps the UTC time itself (never hand-type timestamps), appends atomically (using `flock` when available), records optional `--model MODEL` (or `AO_MODEL`), refuses a body or subject that matches a secret pattern (reporting only the line number), refuses forged headers (`#` headings, `[ROLE-ID]`, or lone `---`/`***`/`===` dividers), and performs rollback-safe truncate on write error:

```bash
scripts/bus_append.sh --from dev-1 --model gemini-flash --to qa-1,coordinator \
  --type RESULT --subject "feat/auth-middleware ready for QA" --ref auto <<'EOF'
- Scope: `src/auth/middleware.ts`, `tests/auth/middleware.test.ts`
- Verification: `npm test -- auth` passed (14/14); log: `status/evidence/dev-1-auth.log`.
EOF
```

Other flags: `--model MODEL` (or `AO_MODEL`), `--ref BRANCH@SHA` to name a ref explicitly, `--bus PATH` for a non-default bus file (e.g. a subproject's or `QA_BUS.md`), `--repo DIR` to resolve `--ref auto` in another checkout.

**Fallback** when the script is not installed: a single-quoted heredoc append (`cat <<'EOF' >> AGENT_BUS.md`), with the timestamp taken from `date -u '+%F %T'` rather than typed by hand.

### 3.2 Message Format & Types

```markdown
### [YYYY-MM-DD HH:MM:SS UTC] <from> [model=<MODEL>] -> <to> | <TYPE> [<branch>@<sha12>] <concise subject>
- <bullets with exact paths, line ranges, commit SHAs, or command output summaries>
```
*(When `--model` / `AO_MODEL` is unset, `[model=<MODEL>]` is omitted.)*

**QA verdict header (branch- and SHA-bound):**

```markdown
### [YYYY-MM-DD HH:MM:SS UTC] qa-1 -> coordinator,dev-1 | QA APPROVE feat/auth-middleware@1a2b3c4d5e6f auth middleware
```

- The author field must contain `qa`, and QA writes the entry itself (`bus_append.sh --type "QA APPROVE"|"QA HOLD" --ref auto`). The coordinator never writes or relays a verdict.
- The body cites evidence: commands run, their outputs, and `file:line` references.
- `verify_atomic_branch.sh` takes the latest verdict for the branch; it must be `QA APPROVE` and its SHA must match HEAD (prefix of 7+ characters). A newer commit, or a later `QA HOLD`, blocks the merge until QA re-reviews.

| `<TYPE>` | Emitter | Purpose |
| --- | --- | --- |
| `TAKEOVER` | New coordinator session / newly spawned agent | Coordinator replacement (posted automatically by `coordinator_lease.sh claim --takeover`), or an agent acknowledging its brief |
| `BRIEF` | Coordinator | Assign scoped atomic task (when file-bus mode is active) |
| `ACTION` | `deploy-agent` / `dev-agent` | State pre-flight intent before mutating shared state |
| `RESULT` | `research-agent` / `dev-agent` / `deploy-agent` | Deliver verified artifacts and checks |
| `CONCERN` | Any worker | Flag unexpected state, failure, or scope collision immediately |
| `QA APPROVE` | `qa-agent` only | Clear `<branch>@<sha12>` for execution or merge (cite evidence) |
| `QA HOLD` | `qa-agent` only | Block `<branch>@<sha12>` with numbered defects + line/log citations |
| `STATUS` | Any agent | Periodic milestone update on long-running lanes |
| `USAGE` *(optional)* | Coordinator | Usage/spend figure and its source when the runtime reports one (e.g. near 75%/90% of a limit) |

### 3.3 Optional `QA_BUS.md` and `status/<agent>.md`

- **`QA_BUS.md`:** Useful in high-throughput swarms when separating `QA APPROVE` / `QA HOLD` verdicts from general chatter helps the Coordinator track gates cleanly. Append with `scripts/bus_append.sh --bus QA_BUS.md` (same rules as the main bus); fallback: a quoted heredoc append (`cat <<'EOF' >> QA_BUS.md`).
- **`status/<agent>.md`:** Optional single-line/short-card snapshot per agent (e.g., `status/dev-1.md`, `status/qa-1.md`). An agent may overwrite **only its own** `status/<name>.md` file.

### 3.4 The Bus Is Local, Not Committed

`AGENT_BUS.md`, `status/peer_comms.jsonl`, `status/peer_comms.jsonl.*`, `status/.peer_comms.jsonl.*`, and `status/evidence/` are local agent coordination (`init_workspace.sh` adds them to `.gitignore`; the repo `.gitignore` also ignores `status/*.flock`, `status/*.lock`, `status/*.tmp`, `status/coordinator.lease`, `status/.coordinator.lease.*`, and `.overwatch/watch.state`). None of them are committed or pushed, so branches never conflict on them.

- With parallel worktrees, keep one bus in the primary checkout and pass `--bus <path>` to `bus_append.sh` from every lane.
- `HANDOFF.md` is the tracked file. Anything another machine or a later session must know (state, decisions, next steps) goes there; cross-machine handoff goes through `HANDOFF.md`, never the bus.

---

## 4. Coordinator Lease & Takeover

Only one session should coordinate a workspace at a time. The lease file `status/coordinator.lease` (key=value: `id`, `since`, `last_seen` in UTC, plus optional `model` and `runtime`) records which one.

```bash
scripts/coordinator_lease.sh status  --id "$SESSION_ID"   # 0 = held by me, 3 = held by another live id, 4 = expired/none
scripts/coordinator_lease.sh claim   --id "$SESSION_ID" --ttl 30 --model claude-opus --runtime claude-code
scripts/coordinator_lease.sh renew   --id "$SESSION_ID"   # at each batch boundary (also honors AO_MODEL / AO_RUNTIME)
scripts/coordinator_lease.sh release --id "$SESSION_ID"   # when handing off cleanly
```

- **Every session checks `status` before acting** on the workspace (dispatching, merging, editing `HANDOFF.md`).
- `claim` refuses while another id holds a non-expired lease. Never pass `--takeover` against a live, healthy Primary Coordinator; use `claim --takeover` only when the prior holder is stale or dead (this appends a `TAKEOVER` entry to the bus). When `--id` changes on takeover or expired-lease claim, stale `model`/`runtime` from the prior holder are cleared (preserved only when the same `--id` renews/re-claims).
- **A returning session that sees itself replaced** (status exit 3) stands down, or posts on the bus and coordinates with the current holder. It does not resume merging or dispatching.
- `scripts/overwatch_watch.sh` warns when the lease goes stale, refuses `--state` resolving to the same path as `--bus` or `--peer-comms`, deduplicates unchanged events via content hashing in `.overwatch/watch.state`, emits `CHECK-FAIL <n>: [streak=<k>]` (streak shown only when `streak > 1`), kills timed-out `--check` process trees (`--check-timeout`, default `60`s), redacts secret-matching `id`/fields in `LEASE` and `PEER:` lines, and supports optional `--peer-comms PATH` watching.

---

## 5. Subdirectory Scoping (Monorepos & Multi-Project Workspaces)

In a workspace holding multiple services, packages, or independent subprojects:

```text
workspace/
├── HANDOFF.md                  # Thin root index + cross-project priorities
├── AGENT_BUS.md                # Cross-project / root coordination only
├── services/
│   ├── billing/
│   │   ├── HANDOFF.md          # Billing architecture, branches, next steps
│   │   └── AGENT_BUS.md        # Billing-specific worker/QA bus (if file-bus mode)
│   └── web-ui/
│       ├── HANDOFF.md          # Web UI state, branches, next steps
│       └── AGENT_BUS.md
```

**When a subdirectory needs its own `HANDOFF.md` & `AGENT_BUS.md`:**
1. It is a nested Git repository or independently versioned/deployed service.
2. Multiple agents work inside that subdirectory across sessions with domain-specific runbooks, environments, or invariants.
3. Dumping its implementation details into root `HANDOFF.md` would bloat context for agents working in sibling directories.

**Scoping Contract:**
- **Root `HANDOFF.md`** stays compact and points to `<subproject>/HANDOFF.md` with a one-line status summary — never duplicate child details upward.
- **Child agents** working inside `services/billing/` read and update `services/billing/HANDOFF.md` (and `services/billing/AGENT_BUS.md` when file-bus mode is active).
- **Cross-boundary changes** (shared contracts, workspace CI, root tooling) update root `HANDOFF.md` and reference affected child docs.

---

## 6. Secret Hygiene Across All Coordination Files

- **NEVER** write passwords, API tokens, SSH private keys, session cookies, webhook secrets, encryption passphrases, or raw `.env` values into `HANDOFF.md`, `AGENT_BUS.md`, `QA_BUS.md`, `status/*.md`, or native board posts.
- Refer to credentials strictly by **variable name, key path, file permissions, and byte length** (e.g., `"API_TOKEN present in .env, mode 0600, len=40"`).
- Always run output-redaction checks (`grep -iE "password|token|secret|key|bearer|authorization"`) before pasting diagnostic logs into any shared artifact. `bus_append.sh` also refuses entries that match a secret pattern.
- **False positives:** add a regex per line to `.overwatch/secret-allowlist` (created by `init_workspace.sh`, read by `overwatch_watch.sh --allowlist`). Allowlist the specific pattern or path, never a broad match.
- **Reporting a hit:** give `file:line` and the pattern name (e.g. `config/app.yml:12 aws-access-key`), never the matched value.

---

## 7. Optional Skill Dependencies (`requires.txt`) & Handoff Registry

- **Skill `requires.txt` convention (optional):** A skill folder or project workspace may declare required **CLI binary names** in `requires.txt` (one binary per line, `#` for comments), which `install.sh` checks via `command -v` when installing skill targets. Runtime `Step 0` sibling-skill lookup and version specifiers remain a future enhancement tracked on GitHub Issue `#22` (item 19).
- **Handoff Registry & `skills_used` metadata (optional):**
  - `HANDOFF.md` may carry a compact `**Skills Used:**` metadata line (or YAML front-matter `skills_used: [...]`) listing active skills/versions so resuming sessions load the exact workflow rules immediately.
  - In multi-stream workspaces, maintain an optional `status/handoff_registry.md` table mapping active `HANDOFF.md` / `PHASE_PROGRESS.md` paths to their owning lane, branch, and last-updated timestamp.
