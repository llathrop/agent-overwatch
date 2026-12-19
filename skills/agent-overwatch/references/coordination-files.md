# Coordination Files, Two-Plane Comms & Built-In Supersession

Standards for `HANDOFF.md`, `status/peer_comms.jsonl`, `AGENT_BUS.md`, `status/evidence/`, coordinator leases, built-in tool supersession, optional `requires.txt` / handoff registry, and monorepo scoping.

---

## 1. Built-In Tool Supersession & Two-Plane Comms

Prefer the host runtime's native coordination primitives over file polling when both exist. Across runtime boundaries, CLI sessions, or sandbox barriers, split coordination into **two planes**:

| Plane | Mechanism | Purpose | Size / Token Profile |
| --- | --- | --- | --- |
| **Control Plane** | Native messaging (`send_message` / board) **or** `scripts/peer_msg.sh` (`status/peer_comms.jsonl` / `--tmp`) | Fast wakes, claims, acks, escalations (`HOLD`/`VETO`/`REDIRECT`) | 1-line JSONL (`--compact`); cheap to poll |
| **Audit Plane** | `AGENT_BUS.md` (`scripts/bus_append.sh`) + `status/evidence/<id>.log` | Durable verdicts (`QA APPROVE`/`HOLD`), `verify_atomic_branch.sh` ledger, raw logs | Linked via `--evidence PATH` / `file:line`; read on demand |

| Environment | Live Control Plane | `AGENT_BUS.md` Audit Role | `HANDOFF.md` Role |
| --- | --- | --- | --- |
| **Native Board / `send_message`** | **Superseded by** native messaging for same-runtime traffic | Optional verdict ledger & cross-session history | Updated at milestones/handoffs |
| **Cross-Runtime / Peer Cluster / Sandbox** | **`scripts/peer_msg.sh`** (`status/peer_comms.jsonl` or `--tmp` `0700`/`0600`) | Durable `RESULT` & `QA APPROVE`/`HOLD` verdicts | Updated at milestones/handoffs |
| **Plain CLI / Multi-Session** | `scripts/peer_msg.sh` and/or `AGENT_BUS.md` | **Primary append-only verdict/audit bus** | **Required living state file** |

- **Control/Audit Deduplication:** Never paste identical multi-paragraph prose into both `peer_comms.jsonl` and `AGENT_BUS.md`. Keep `peer_msg.sh` wakes to **1-line pointers** (`branch@SHA` + `AGENT_BUS.md:<line>` or `--evidence PATH`), store raw test/deploy logs in `status/evidence/<id>.log`, and archive `AGENT_BUS.md` only when quiescent (§3.4).

### 1.1 `scripts/peer_msg.sh` (Compact JSONL Control Plane)

```bash
scripts/peer_msg.sh send --from dev-1 --to qa-1,coordinator --type QA_REQ \
  --summary "feat/auth ready: AGENT_BUS.md:42" --model gemini-flash \
  --ref feat/auth@1a2b3c4d5e6f --evidence status/evidence/dev-1-tests.log [--repo DIR]
scripts/peer_msg.sh send --from qa-1 --to coordinator --type QA_VERDICT \
  --summary "QA APPROVE feat/auth@1a2b3c4d5e6f" --tmp
scripts/peer_msg.sh read [--file PATH | --tmp] [--repo DIR] [--since ID] [--tail N] [--to ROLE] [--type TYPE] [--compact]
scripts/peer_msg.sh rotate [--file PATH | --tmp] [--repo DIR] [--keep N]   # default keep=200
scripts/peer_msg.sh peers [--file PATH | --tmp] [--repo DIR] [--stale MIN] [--offline MIN]
```

- **Types & engine:** `--type` supports `BRIEF`, `CLAIM`, `STATUS`, `RESULT`, `QA_REQ`, `QA_VERDICT`, `ACK`, `HANDOFF`, `HOLD`, `VETO`, `REDIRECT`. Read filters also accept `--to-filter` / `--type-filter`. Uses `python3` with a POSIX `awk` fallback; locking separates `${FILE}.flock` (never unlinked) from `O_EXCL` fallback `${FILE}.excl.lock`.
- **Peer liveness (`peers`):** Outputs one sorted line per sender (`peer=... model=... state=online|stale|offline age=<m>m last_type=... last_ts=...`) derived from existing JSONL entries (no extra state file; any message from that sender resets age). Defaults: `--stale 10`, `--offline 30` (`3 * --stale` if omitted); `PEER_MSG_NOW_EPOCH` overrides UTC epoch for tests.
- **`QA_REQ` check:** `send --type QA_REQ` prints `[WARN]` to stderr if no `--to` recipient contains `qa`, keeping `bus_append.sh` verdict validation aligned.
- **`--tmp` & `PEER_MSG_TMP_ROOT` hardening:** Writes `$PEER_MSG_TMP_ROOT/<uid>-<hash>/peer_comms.jsonl` (default `/tmp/agent-overwatch`, `0700`/`0600`, refusing symlinks or group/world access). `PEER_MSG_TMP_ROOT` rejects relative paths, `.`/`..`, missing parents, symlinked ancestors, non-root/non-self parent ownership, and group/world-writable parents lacking sticky bit (checked via `stat -f '%Mp%Lp'` + `[[ -k ]]` on macOS/BSD and `stat -c '%a'` on Linux).

---

## 2. `HANDOFF.md` Schema (Living Single Source of Truth)

Lets any worker or returning session orient in under 60 seconds without reading full commit history:

```markdown
# HANDOFF — <Project or Service Name>

## 1. System / Architecture Summary
- Stack, runtime hosts, entry points, constraints. (Root workspace: link child `HANDOFF.md` files.)

## 2. Current State (as of YYYY-MM-DD HH:MM UTC)
- **Coordinator:** `<session id>` (lease in `status/coordinator.lease`)
- **Active branch(es):** `<branch>` (in progress / awaiting QA / merged)
- **Recently completed:** Concise bullets with commit SHAs / PR numbers.
- **Known blockers or risks:** Owner and mitigation.

## 3. Ordered Next Steps
1. Next atomic task + target branch + assigned role.

## 4. Subprojects (if applicable)
- `<service-a>/HANDOFF.md` — concise one-line status
```

- **Maintenance:** Update at milestone/branch/priority changes under a single owner (Coordinator/Lead). History and raw logs belong in `AGENT_BUS.md` / `status/evidence/`, not here.
- **Size caps:** Keep each non-table line and pipe-delimited table cell `<= 200` chars and total lines `<= 150` (`verify_atomic_branch.sh --check-handoff` — auto-run when `HANDOFF.md` is in diff; dev pre-QA checks may add `--pre-qa --quiet`, which exits `3` on `[PRE-QA PASS]` and is **NOT a merge gate** — WARNs `> 150` lines and FAILs `> 160` lines or any line/cell `> 200` chars).
- **Perishable live-host facts & 429 pauses:** Timestamp live-host observations (deployed SHA, RAM/disk, service health) and treat un-rechecked host facts as stale after any deploy, reboot, or multi-hour gap. On 429/usage pauses, record running lanes, `branch@SHA`, pending verdicts, and next step here.
- **No circular handoff branches:** Update `HANDOFF.md` inside the work branch before QA without hardcoding `main`'s future merge SHA (`git log -1` gives `HEAD`). Never cut a separate branch solely to record a merge; minor post-merge bookkeeping tweaks may stay uncommitted until the next real branch.

---

## 3. `AGENT_BUS.md` & `QA_BUS.md` Schemas

### 3.1 Atomic Append & Rotation

Parallel agents **MUST NEVER** update `AGENT_BUS.md` or `QA_BUS.md` via full-file rewrite or read-then-patch edits. Always:

1. Check the last ~20 lines (`tail -n 20`) instead of reading the entire bus.
2. Append via `scripts/bus_append.sh` (stamps UTC time, locks with `flock`, honors `--model` / `AO_MODEL`, rejects secret patterns by line number only, rejects forged headers `#` / `[ROLE-ID]` / lone `---`/`***`/`===`, rollback-truncates on write error; fallback if uninstalled: `cat <<'EOF' >> AGENT_BUS.md` with `date -u '+%F %T'`; for quiescent archival see `--rotate` in §3.4):

```bash
scripts/bus_append.sh --from dev-1 --model gemini-flash --to qa-1,coordinator \
  --type RESULT --subject "feat/auth-middleware ready for QA" --ref auto <<'EOF'
- Scope: `src/auth/middleware.ts`, `tests/auth/middleware.test.ts`
- Verification: `npm test -- auth` passed (14/14); log: `status/evidence/dev-1-auth.log`.
EOF
```

Flags: `--model MODEL`, `--ref BRANCH@SHA|auto`, `--bus PATH` (e.g. `QA_BUS.md` or root bus from a worktree), `--repo DIR`, `--rotate [--keep-entries N]`.

### 3.2 Message Format & Types

```markdown
### [YYYY-MM-DD HH:MM:SS UTC] <from> [model=<MODEL>] -> <to> | <TYPE> [<branch>@<sha12>] <concise subject>
- <bullets with exact paths, line ranges, SHAs, or command output summaries>
```
*(When `--model` / `AO_MODEL` is unset, `[model=<MODEL>]` is omitted.)*

**QA verdict header (`--type "QA APPROVE"|"QA HOLD" --ref auto`):**
- Author must contain `qa`, and QA writes the entry itself (Coordinator never writes or relays verdicts).
- Body cites observed commands, outputs, and `file:line`. `verify_atomic_branch.sh` checks the latest verdict for the branch: must be `QA APPROVE` matching `HEAD` (7+ char SHA prefix); any later commit or `QA HOLD` blocks merge.

| `<TYPE>` | Emitter | Purpose |
| --- | --- | --- |
| `TAKEOVER` | New Coordinator / spawned agent | Coordinator replacement (`coordinator_lease.sh claim --takeover`) or brief ack |
| `BRIEF` | Coordinator | Assign scoped atomic task (file-bus mode) |
| `ACTION` | `deploy-agent` / `dev-agent` | Pre-flight intent before mutating shared state |
| `RESULT` | `research` / `dev` / `deploy` | Deliver verified artifacts and checks |
| `CONCERN` | Any worker | Flag unexpected state, failure, or scope collision |
| `QA APPROVE` | `qa-agent` only | Clear `<branch>@<sha12>` with observed evidence |
| `QA HOLD` | `qa-agent` only | Block `<branch>@<sha12>` with numbered `B1..Bn` + `file:line`/log citations |
| `STATUS` | Any agent | Periodic milestone update on long-running lanes |
| `USAGE` *(opt)* | Coordinator | Spend/limit figure and source when runtime reports it (~75%/90%) |

### 3.3 Optional `QA_BUS.md`, `status/<agent>.md` & Local Gitignore Scope

- **`QA_BUS.md`:** Separates `QA APPROVE`/`QA HOLD` verdicts from general chatter in high-throughput swarms (`bus_append.sh --bus QA_BUS.md`; fallback: quoted heredoc).
- **`status/<agent>.md`:** Optional single-card snapshot per agent; an agent may overwrite **only its own** `status/<name>.md`.

### 3.4 Rotation & Local Gitignore Scope

- **Rotation (`--rotate`):** `scripts/bus_append.sh --rotate [--keep-entries N]` (default `40`) archives older entries to `status/archive/AGENT_BUS-<UTC>.md` (gitignored, `0600` under `0700` dir), writes a `0600` `.pre-rotate.bak` before truncating, and rewrites the active bus in place under the same lock. **Rotate only when no lane awaits merge and agents are quiescent** — archiving a pending lane's `QA APPROVE` causes `verify_atomic_branch.sh` to fail closed, and no lockless / heredoc fallback appends may run during `--rotate` (pre-write size/cksum check is best-effort). External line-offset tailers reset when line count drops (`<!-- Archived N entries ... -->` marker); mid-rewrite readers fail closed (`verify_atomic_branch.sh`) or rescan/dedup (`overwatch_watch.sh`).
- **Never committed:** `AGENT_BUS.md`, `AGENT_BUS-*.md`, `status/archive/`, `status/peer_comms.jsonl`, `status/peer_comms.jsonl.*`, `status/.peer_comms.jsonl.*`, `status/evidence/`, and `.overwatch/*.state` (`init_workspace.sh` adds the core patterns to `.gitignore`; repo `.gitignore` also ignores `status/*.flock`, `status/*.lock`, `status/*.tmp`, `status/coordinator.lease`, `status/.coordinator.lease.*`). Already-initialized downstream projects should re-run `init_workspace.sh` (or add `status/archive/` and `AGENT_BUS-*.md` to `.gitignore`) before their first `--rotate`. With parallel worktrees, share one primary bus via `--bus <path>`. Cross-machine state goes in `HANDOFF.md`, never the bus.

---

## 4. Coordinator Lease & Watcher

`status/coordinator.lease` (`id`, `since`, `last_seen` UTC, optional `model`, `runtime`) prevents split-brain coordination:

```bash
scripts/coordinator_lease.sh status  --id "$SESSION_ID"   # 0=mine, 3=other live id, 4=expired/none
scripts/coordinator_lease.sh claim   --id "$SESSION_ID" --ttl 30 --model claude-opus --runtime claude-code
scripts/coordinator_lease.sh renew   --id "$SESSION_ID"   # at each batch boundary / >=1x per TTL (honors AO_MODEL / AO_RUNTIME)
scripts/coordinator_lease.sh release --id "$SESSION_ID"
```

- **Claim once & renew on schedule:** Check `status` before acting; `claim` **once per session** (do not re-claim redundantly inside a valid session) and `renew` **at each batch boundary (and at least once per TTL)** so the lease never lapses mid-turn (`HANDOFF.template.md`).
- **Takeover & preemption:** `claim` refuses while another live id holds the lease. Use `claim --takeover` **only** when the prior holder is stale/dead (appends `TAKEOVER`; clears stale `model`/`runtime` when `--id` changes, preserving them only when the same `--id` renews/re-claims). A session seeing exit `3` stands down or coordinates on the bus.
- **`scripts/overwatch_watch.sh`:** Emits `LEASE stale:`, deduplicates unchanged events via content hashes in `.overwatch/watch.state`, prints `CHECK-FAIL <n>: [streak=<k>]` when `streak > 1`, kills timed-out `--check` trees (`--check-timeout`, default `60`s), and redacts secret-matching fields in `LEASE`, `PEER:`, and `UNACKED:` lines:
  - **Multi-file watch:** Repeatable `--bus PATH` and `--peer-comms PATH` (`[<path>] ` prefix added when `> 1` file of that kind); refuses `--state` matching any watched path; `--since-now` seeds offsets for both.
  - **Cutout watchdog (`--qa-req-timeout MIN`):** Emits `UNACKED: <id> to=<to> age=<m>m (<type>)` once per unanswered `QA_REQ`/`BRIEF` at/past `MIN` (`OVERWATCH_NOW_EPOCH` overrides epoch; parser failures warn on stderr). Counts as answered on later `ACK`/`STATUS`/`QA_VERDICT`/`RESULT` from a listed recipient, citing `<id>` in `summary`, or (`QA_REQ` only) from a `qa`-containing sender with non-empty matching `ref` (ignoring requester self-pings unless requester is in `to`).

---

## 5. Subdirectory Scoping (Monorepos & Multi-Project Workspaces)

```text
workspace/
├── HANDOFF.md                  # Thin root index + cross-project priorities
├── AGENT_BUS.md                # Cross-project / root coordination only
└── services/billing/{HANDOFF.md,AGENT_BUS.md}
```

Create subdir files when a nested repo/service is independently deployed, has domain-specific runbooks/invariants, or would bloat root `HANDOFF.md`. Root `HANDOFF.md` keeps one-line status links downward (never duplicates child details upward); child agents update their subdir files; cross-boundary changes update root `HANDOFF.md` and link affected subdirs.

---

## 6. Secret Hygiene & Optional Metadata (`requires.txt`, Registry)

- **Secret hygiene:** Never write passwords, tokens, SSH keys, cookies, or `.env` values into coordination files. Cite metadata only (`"API_TOKEN in .env, mode 0600, len=40"`), run redaction grep before pasting diagnostics, add narrow regexes to `.overwatch/secret-allowlist` (`init_workspace.sh`; `overwatch_watch.sh --allowlist`), and report hits as `file:line pattern-name` only.
- **Optional `requires.txt`:** Lists required CLI binary names (one per line, `#` comments) checked by `install.sh` via `command -v` (runtime `Step 0` sibling-skill lookup & version specifiers tracked on Issue `#22` item 19).
- **Optional Handoff Registry / `skills_used`:** `HANDOFF.md` may carry `**Skills Used:**` (or YAML `skills_used: [...]`), and multi-stream workspaces may map active `HANDOFF.md` / `PHASE_PROGRESS.md` paths, lanes, branches, and timestamps in `status/handoff_registry.md`.
