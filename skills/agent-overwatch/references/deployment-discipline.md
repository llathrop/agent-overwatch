# Risk-Proportional Deployment Discipline

Gated multi-phase rollout discipline for **state-changing infrastructure, host, database, network, or service operations**.

> **Risk-Proportional Activation:** Read-only research, code exploration, and pure local code/doc branches **skip** this playbook. Load this reference ONLY when an operation mutates live runtime state, remote hosts, databases, clusters, or shared infrastructure.

---

## 1. The 9-Phase Gated Sequence

Execute state-changing rollouts in strict order. Never jump from discovery straight to live mutation.

| Phase | Owner | Output / Gate |
| --- | --- | --- |
| **1. Contract** | Coordinator + Deployer | Written 4-part contract + target lock (`target:<resource>`) |
| **2. Discover** | `research-agent` / `deploy-agent` | Read-only live state snapshot, versions, topology, disk/backup check |
| **3. Design** | `research-agent` / `deploy-agent` | Atomic step plan + exact commands + `plan:<file>@<sha256-12>` |
| **4. Pre-gate QA** | `qa-agent` (read-only) | `QA APPROVE` bound to `plan:<file>@<sha256-12>` (or `HOLD` / `VETO`) |
| **5. Gated apply** | `deploy-agent` | Backups verified (`0600`/`0700`), dry-run passed, `ACTION` logged, atomic apply |
| **6. Verify** | `deploy-agent` | Re-runnable `verify()` probe + logs + metrics posted to `status/evidence/` |
| **7. Post-gate QA** | `qa-agent` (read-only) | Audits posted `verify()` & `overwatch_watch.sh` outputs (`QA APPROVE` / `HOLD` / `VETO`) |
| **8. Docs sync** | `docs-agent` / `deploy-agent` | Fold `docs_delta` into `PHASE_PROGRESS.md`, `HANDOFF.md`, runbooks |
| **9. Hand-off** | Coordinator | Release target lock, post final Facts Fence, report milestone to user |

---

## 2. The 4-Part State-Changing Contract

Every state-changing plan MUST define all four parts before Phase 4 (`Pre-gate QA`) can approve it:

1. **Rollback Story:** How to revert, who executes it, exact restore commands, and the explicit stop/trigger condition (e.g., error rate > threshold, non-200 `/health` after 30s).
2. **Evidence Checklist:** Every command the deployer will run plus the expected healthy output (exit code, service status, checksum, HTTP status).
3. **Re-runnable `verify()` Check:** An idempotent, read-only verification command/script that can be run safely before apply (baseline), during rollout, after apply, and after rollback.
4. **Gated Execution:** Zero runtime mutations occur before `qa-agent` posts `QA APPROVE` bound to `plan:<file>@<sha256-12>`.

### Pre-Intervention Evidence Preservation (Phase 5 Pre-Flight)

Before any state-resetting action (restart, recreate, log truncation, or rollback), capture volatile diagnostic state that the intervention itself will erase (e.g., cgroup `memory.stat`, file `mtime`s, failing service logs) into `status/evidence/`. Never wipe root-cause evidence while restoring service.

### Irreversible / Non-Rollbackable Operations

When an operation cannot be cleanly rolled back in place (e.g., OS reimage, partition wipe, destructive schema drop, hardware flash), substitute the Rollback Story with three mandatory safeguards:
- **Anti-Mistarget Identity Check:** Verify at least two independent host/device identifiers (e.g., `hostname` + hardware serial/UUID/MAC + IP) and require explicit match before destructive action.
- **Explicit Abort Criteria:** Concrete conditions under which the operator halts immediately prior to the point of no return.
- **Re-Provision Path:** Documented rebuild/bootstrap procedure and verified backup location to restore service from scratch if the operation fails partway.

---

## 3. Target-Serialized Lanes

- **One writer per mutable target:** Assign an exclusive target lane (`target:<host-or-resource>`, e.g., `target:prod-db-1`, `target:core-switch`) before Phase 5. Two agents MUST NEVER mutate the same host, switch, database, or lockable service concurrently.
- **Parallelism across independent targets:** Separate hosts or decoupled services may run concurrent `deploy-1..N` lanes only when they share no rolling lock, shared migration, or upstream dependency.
- **Live overwatch:** Run `scripts/overwatch_watch.sh --once` under a monitor loop with `--check '<verify-cmd>'` and `--peer-comms` (optional) so `qa-agent` wakes on `BUS:`, `SECRET?`, or `CHECK-FAIL` lines.

---

## 4. Facts Fence & Live Progress Doc

Maintain an append-only progress log during multi-phase operations using [PHASE_PROGRESS.template.md](../templates/PHASE_PROGRESS.template.md). At every phase boundary (and immediately on `HOLD`, `VETO`, or pause), emit a **Facts Fence**:

```yaml
facts_fence:
  phase: "<1..9 name>"
  phase_result: "<PASS | HOLD | VETO | PAUSED>"
  facts:
    - "<exact command + exit code + observed output summary>"
  target_state: "<live service/host/rollback status as verified now>"
  next_blockers: "<none | B1: ...>"
  docs_delta: "<runbook/HANDOFF/config doc changes folded or pending>"
```

- **Zero unverified claims:** Every line in `facts` must come from an observed command or file read after the last mutation.
- **Veto behavior:** On `VETO`, `deploy-agent` stops immediately, leaves the armed rollback in place (or executes rollback per contract), and emits a Facts Fence capturing `target_state`.

---

## 5. Silent-Death Recovery Dance

If a deployment worker or subagent stops responding, drops mid-turn, or times out without posting a closing Facts Fence:

1. **Resume first:** Attempt to resume the interrupted worker session once with a status-check prompt.
2. **If resume returns empty or fails:** Relaunch a fresh worker assuming **nothing from the interrupted step completed safely**.
3. **Re-read live state before acting:** Run the idempotent `verify()` check and inspect host/process/backup state directly—never assume a half-finished command succeeded or failed cleanly.
4. **Log the failure:** Record the silent death, observed live state, and recovery action in `PHASE_PROGRESS.md` and `AGENT_BUS.md` (or `peer_msg.sh --type STATUS`) before continuing.

---

## 6. Safe Pause on Rate Limits or Interruptions

On HTTP 429, quota exhaustion, or user pause during a multi-phase rollout:
- **Never abandon an unverified mid-flight mutation.** Finish and `verify()` the current atomic step, OR execute the armed rollback to return to a known-good checkpoint.
- Emit a `phase_result: PAUSED` Facts Fence in `PHASE_PROGRESS.md` and update `HANDOFF.md` with the exact phase, `plan:<file>@<sha256-12>`, active target lock, and next resume command.

---

## 7. Declarative Pipelines Option

When the target environment supports declarative tooling (Ansible, Terraform/OpenTofu, Helm, Nix, Docker Compose, systemd unit files):
- Prefer committing declarative manifests in an atomic Git branch over ad-hoc imperative SSH edits.
- Include dry-run/plan output (`terraform plan`, `ansible-playbook --check --diff`, `docker compose config`) in Phase 4 (`Pre-gate QA`) evidence.
- Keep secrets out of tracked manifests; source via environment variables, vault files (`0600`), or secret managers.
