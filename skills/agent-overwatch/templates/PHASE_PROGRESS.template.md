# PHASE_PROGRESS: <Operation / Rollout Title>

> **Append-only live progress log** for state-changing operations (see `references/deployment-discipline.md`). Never delete earlier phase entries; append each boundary's Facts Fence in chronological order.

- **Operation ID:** `<OP-YYYYMMDD-01>`
- **Target System / Resource:** `target:<host-or-resource>`
- **Plan Ref:** `plan:<path/to/plan.md>@<sha256-12>`
- **Coordinator:** `<session-id>` (`<model>`)
- **Deployer:** `<deploy-agent-id>` (`<model>`)
- **QA Auditor:** `<qa-agent-id>` (`<model>`)
- **Armed Rollback Point:** `<backup-path / snapshot-id / image-tag + revert cmd>`

---

## Phase Tracker

| # | Phase | Status (`PENDING`/`ACTIVE`/`PASS`/`HOLD`/`VETO`/`PAUSED`) | Ref / Evidence |
| --- | --- | --- | --- |
| 1 | Contract | `PENDING` | 4-part contract + target lock |
| 2 | Discover | `PENDING` | Live state snapshot |
| 3 | Design | `PENDING` | `plan:<file>@<sha256-12>` |
| 4 | Pre-gate QA | `PENDING` | `QA APPROVE` on plan SHA |
| 5 | Gated apply | `PENDING` | Backup + dry-run + apply |
| 6 | Verify | `PENDING` | Idempotent `verify()` output |
| 7 | Post-gate QA | `PENDING` | `QA APPROVE` on post-apply evidence |
| 8 | Docs sync | `PENDING` | `docs_delta` folded into `HANDOFF.md` / runbooks |
| 9 | Hand-off | `PENDING` | Target lock released + user summary |

---

## Ruled Out / Do Not Repeat *(optional)*
- **`<Dead end / rejected path>`:** `<Why it failed or is unsafe — do not retry without changed preconditions>`

---

## Append-Only Phase Log (Facts Fences)

### Phase <N>: <Phase Name> — <YYYY-MM-DD HH:MM UTC>

```yaml
facts_fence:
  phase: "<N. Name>"
  phase_result: "<PASS | HOLD | VETO | PAUSED>"
  facts:
    - "<cmd -> exit 0; observed key output>"
    - "<backup/checksum/service state observed>"
  target_state: "<current live state and armed rollback status>"
  next_blockers: "<none | B1 [target/file:line]: issue -> fix criterion>"
  docs_delta: "<none | updated HANDOFF.md / runbook path>"
```
