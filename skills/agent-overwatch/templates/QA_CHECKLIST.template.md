# QA Overwatch Verification Checklist

**Audit Date:** `<YYYY-MM-DD HH:MM UTC>`  
**Auditor (QA Agent ID & Model):** `<qa-agent-id>` (`<qa-model>`)  
**Target Pull Request / Branch:** `PR #<N>` (`<branch-name>` -> `<target-branch>`)  
**Workstream / Operation ID:** `<WS-ID | OP-ID>`  
**Reviewed Ref:** `<branch-name>@<sha12>` or `plan:<file>@<sha256-12>` *(any later commit or plan edit invalidates this review)*  
**Overall Decision:** `[ APPROVE | HOLD | VETO ]`

---

## 1. Plan Audit (Pre-Execution)

- [ ] **Verified Facts & Scope:** Every claimed file path, version, digest, or API behavior is verified (or marked inferred); file/target ownership does not collide with concurrent lanes.
- [ ] **Plan Digest Bound:** Pre-gate ref uses `plan:<file>@<sha256-12>` (`sha256sum <file>`).
- [ ] **4-Part Contract (if state-changing):** Rollback story (or anti-mistarget + abort + re-provision path for irreversible ops), evidence checklist, re-runnable `verify()` probe, and gated apply order are all present.
- [ ] **Failure Modes & Races:** Ordering dependencies, timeouts, and stop criteria are explicitly handled.

---

## 2. Diff Audit (Pre-Merge Code & Docs)

- [ ] **Atomic Scope & Re-QA Delta:** Diff stays strictly inside assigned slice/branch (for `QA HOLD` remediation, inspect `old_sha..new_sha` diff + `B1..Bn` fixes).
- [ ] **Zero-Token Pre-QA Gates Passed:** `dev-agent` posted clean outputs after final edit for syntax/lint (`bash -n`, `shellcheck`), `check_skill_refs.sh` (if skill edited), test suites, and `verify_atomic_branch.sh --pre-qa --quiet --check-handoff` (exits `3` on `[PRE-QA PASS]`; **NOT a merge gate**).
- [ ] **Logic & Hygiene:** Boundary/error paths handled cleanly; zero dead code, debug logs, or skipped/relaxed assertions.
- [ ] **Secret Scan Clean:** `verify_atomic_branch.sh --repo . --base <target>` clean across final files AND every commit in `merge-base..HEAD` (a deleted secret still fails; rotate + `git filter-repo`).
- [ ] **Docs & Handoff:** `HANDOFF.md` stays within size caps (<= 150 lines target; WARN >150, FAIL >160 lines or any line/table cell >200 chars) and reflects changed behavior/flags.

---

## 3. Pre-Gate Deploy Audit (Before Mutating Live State)

- [ ] **Pre-Gate Plan Approved:** `QA APPROVE` exists on `plan:<file>@<sha256-12>` and target lane lock (`target:<resource>`) is exclusive.
- [ ] **Backup & Permissions:** Pre-change backup/snapshot exists, is non-empty, checksummed, and uses `0600`/`0700` where sensitive.
- [ ] **Dry-Run & Rollback Armed:** `--dry-run` / `--check` / config validation passed; rollback command and trigger thresholds are verified and armed.

---

## 4. Post-Gate Deploy Audit (After Gated Apply & Verify)

- [ ] **Telemetry & `verify()` Green:** Deployer posted `ACTION`, `RESULT`, and idempotent `verify()` output (HTTP `200`, healthy `systemctl`/`docker compose ps`, zero new error regressions in logs).
- [ ] **Overwatch Clean:** `overwatch_watch.sh` `--check` probes and secret checks report zero unhandled `CHECK-FAIL` or `SECRET?` events.
- [ ] **Facts Fence & Docs Sync:** `PHASE_PROGRESS.md` records a verified `facts_fence` (`phase_result`, `facts`, `target_state`, `next_blockers`, `docs_delta`) and `HANDOFF.md` is updated.
- [ ] **Secret Hygiene:** Rollout logs, `status/evidence/*.log`, and bus entries contain zero secret values.

---

## 5. QA Overwatch Verdict

### Evidence (Required for APPROVE as well as HOLD / VETO)
Cite every inspected file (`file:line`), reviewed `git diff` range, and **observed** command output posted by the owning lane against `<branch-name>@<sha12>` or `plan:<file>@<sha256-12>`. Never approve without observed evidence.

- [ ] **Weakest-Link & Flip-Condition:** Separate *observed facts*, *assumptions*, and *missing evidence*; verdict is bounded by the weakest unverified premise (never averaged) and names the single condition that would flip it.

| # | Inspected Artifact / Posted Check | Exit Code / Ref | Observed Result (counts / `file:line`) |
| --- | --- | --- | --- |
| 1 | `<e.g. git diff main...HEAD>` | `<branch>@<sha12>` | `<files & lines reviewed>` |
| 2 | `<e.g. posted bash -n / shellcheck / tests>` | `0` | `<passed: N failed: 0>` |
| 3 | `verify_atomic_branch.sh --repo . --base <target> --require-cross-model-qa --author-model <model>` | `<0/1>` | `<gate summary>` |

### Numbered Blockers (Required for HOLD / VETO)
Use `B1..Bn` with exact `file:line` (or log line) and a checkable fix criterion:
- `B1 [<file:line>]: <concise defect> -> Fix criterion: <exact condition to pass re-QA>`
- `B2 [<file:line>]: <concise defect> -> Fix criterion: <exact condition to pass re-QA>`

### Posting the Verdict (QA writes it; coordinator never relays it)

```bash
./skills/agent-overwatch/scripts/bus_append.sh --bus AGENT_BUS.md --repo <worktree> \
  --from <qa-role> --model <qa-model> --to <author-role>,coordinator --type "QA APPROVE" \
  --subject "<short reason>" --ref auto <<'EOF'
Evidence:
1. Inspected `<file:line-range>` on `<branch>@<sha12>`
2. Verified posted `<command>` -> exit 0, <result>
EOF
# Optional control-plane wake:
./skills/agent-overwatch/scripts/peer_msg.sh send --from <qa-role> --to <author-role>,coordinator \
  --type QA_VERDICT --model <qa-model> --ref <branch>@<sha12> --summary "QA APPROVE: <short reason>"
```

Use `--type "QA HOLD"` (finish current atomic step, start nothing new) or `--type VETO` via `peer_msg.sh` (stop immediately, leave armed rollback in place, emit Facts Fence). For plan pre-gates, pass `--ref "plan:<file>@<sha256-12>"`.

### Decision Block

```text
======================================================================
QA VERDICT: [ APPROVE | HOLD | VETO ]
======================================================================
Ref:         <branch-name>@<sha12> | plan:<file>@<sha256-12>
Status:      <APPROVED | HOLD (remediate B1..Bn) | VETO (stopped, rollback armed)>
Auditor:     <qa-role> (<qa-model>)
Timestamp:   <stamped by bus_append.sh>
Bus entry:   <header line printed by bus_append.sh>
======================================================================
```
