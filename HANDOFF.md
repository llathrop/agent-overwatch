# HANDOFF — Agent Overwatch

> Caps: <=150 lines (fail >160), <=200 chars per line or table cell. Detail goes to local `AGENT_BUS.md` (`scripts/bus_append.sh`) and `status/evidence/`.

## 1. System / Architecture Summary

Cross-platform multi-agent workflow skill: parallel lanes, mandatory independent read-only QA, atomic Git/GitHub branching, Two-Plane comms, and phase-gated deploy discipline.

- **Root files:** `README.md`, `install.sh` (`--build`, `--check-build`, `--link`, `--uninstall`, `requires.txt` check), `plugin.json`, `.claude-plugin/{plugin,marketplace}.json`, `.gitignore`.
- **Roles & Dist:** `agents/{qa,dev,deploy,research}-agent.md` -> `dist/{claude,antigravity,codex}/agents/` (via `./install.sh --build`).
- **Skill (`skills/agent-overwatch/`):** `SKILL.md`, 5 `references/` (`agent-roles`, `coordination-files`, `deployment-discipline`, `git-and-github-workflow`, `model-routing-and-scaling`).
- **Templates (5):** `HANDOFF`, `SUBDIR_HANDOFF`, `AGENT_BUS`, `QA_CHECKLIST`, `PHASE_PROGRESS`.
- **Scripts (7):** `bus_append`, `check_skill_refs`, `coordinator_lease`, `init_workspace`, `overwatch_watch`, `peer_msg`, `verify_atomic_branch`.
- **Local coordination (git-ignored):** `AGENT_BUS.md`, `status/peer_comms.jsonl`, `status/evidence/`, `status/coordinator.lease`, `.overwatch/*.state`.

## 2. Current State (as of 2026-12-19 02:34 UTC)

- **Remote:** `https://github.com/llathrop/agent-overwatch` (`main` at `a06a011`, PR `#40` merged; see `git log -1` for current HEAD).
- **Active Issue `#41` lanes:** `feat/cost-efficiency-scripts` (Lane A: script/test flags) & `docs/token-efficiency-and-dedup` (Lane B: minified refs + dedup/path-scoped rules, pending QA).
- **Path-scoped docs checks:** `check_skill_refs.sh --skill-dir skills/agent-overwatch` PASS (5/5); `HANDOFF.md` caps verified (`<=150` lines, `<=200` chars/line+cell).
- **Baseline main test suites (at `a06a011`):** `test_verify_and_bus` 77/0; `test_watch_and_lease` 200/0; `test_peer_comms` 168/0; `test_install` 165/0 (610/0 total).

## 3. Recently Completed (`#22`, `#23`, `#29`, `#40` + Issue `#41` Lane B)

| Batch / PR | Branch / Commit | Delivered |
|---|---|---|
| `#3`–`#21` | `main` history | Atomic gate (`verify_atomic_branch.sh`), `bus_append.sh`, `coordinator_lease.sh`, `overwatch_watch.sh`, `--link`/`--build`, Antigravity `tools:` |
| `#16`–`#21` | `main` history | QA logic/direction-only boundary, per-subagent model tiering authorization, no circular `HANDOFF.md` merge branches |
| `#24` / PR `#27` | `7296e28` (`feat/peer-comms-and-hardening`) | Two-Plane `peer_msg.sh` (`status/peer_comms.jsonl` & `--tmp` 0700/0600, awk fallback), `bus_append.sh --model` & rollback |
| `#24` / PR `#27` | `7296e28` (`feat/peer-comms-and-hardening`) | `coordinator_lease.sh --model`/`--runtime`; `overwatch_watch.sh --peer-comms`, streak, redaction; `--require-cross-model-qa` & `--check-handoff` |
| `#25` / PR `#28` | `9c2ccb8` (`feat/phase-discipline-cross-model-efficiency`) | `deployment-discipline.md` (9-phase pipeline, 4-part contract, target locks, Facts Fences), `PHASE_PROGRESS.template.md` |
| `#25` / PR `#28` | `9c2ccb8` (`feat/phase-discipline-cross-model-efficiency`) | `check_skill_refs.sh`, cross-model QA, Graceful Fallback, zero-token gates, diff-only Re-QA, `test_watch_and_lease.sh:498` |
| `#22, #23, #26` / PR `#30` | `2466969` (`feat/agents-installer-sync`) | Updated `agents/*` + rebuilt `dist/`; `install.sh` `requires.txt` check; `tests/test_install.sh`; `HANDOFF.md` sync |
| `Part of #29` / PR `#31` | `ee10fa9` (`feat/peer-liveness-watchdog`) | `peer_msg.sh peers` + `PEER_MSG_TMP_ROOT` hardening + `QA_REQ` qa-warn; `overwatch_watch.sh` multi-`--bus`/`--peer-comms` & `--qa-req-timeout` |
| `Part of #29` / PR `#32` | `11f82ba` (`docs/peer-modes-and-user-updates`) | Formalized `peer-bus` vs `spawned-cli` modes, `origin` vs local-only PR rules, newcomer-clear user updates, `agents/{qa,dev}-agent.md` + `dist/` |
| PR `#40` | `a06a011` (`docs/fpf-evidence-discipline`) | Pre-intervention evidence preservation, weakest-link/flip-condition QA & research rules, perishable live-host evidence, `Ruled Out` sections |
| Issue `#41` Lane B | `docs/token-efficiency-and-dedup` (pending QA) | Minified `agent-roles.md` & `coordination-files.md`, multi-agent default + trivial-only exception, path-scoped gates, control/audit dedup, cache/quiet rules |

## 4. Key Conventions & Portability Notes

- **Multi-Agent Default:** Parallel multi-agent + independent QA remain default for all coding/multi-file/deploy work; single-agent only for trivial 1-2 line typo/doc tweaks.
- **Two-Plane Comms & Dedup:** Use 1-line `peer_msg.sh --compact` wakes (`branch@SHA` + `AGENT_BUS.md:<line>`); rotate bus with `bus_append.sh --rotate`; claim lease once, renew near expiry.
- **Path-Scoped Zero-Token Gates:** Run only checks matching changed paths (`--pre-qa --quiet` on `verify_atomic_branch.sh`) before waking QA; keep static brief context first for prompt caching.
- **Diff-Only Re-QA:** After `QA HOLD`, QA audits `old_sha..HEAD` and numbered `B1..Bn` fixes only without re-reading unchanged files.
- **Model Routing & Graceful Fallback:** Use Economy/Standard/Frontier (`--require-cross-model-qa`) when available; fall back to default/inherited model if restricted.
- **Portability:** Pure Bash 3.2+ (`no declare -A`, `mapfile`, `${v,,}`, `&>>`). Host notes: uutils 0.10.0 `mkdir` non-atomic; BusyBox `flock` lacks `-w`; `--network none` for `bash:3.2` tests.
- **Escalation & Hygiene:** `HOLD`/`VETO` (`qa-agent` only), `REDIRECT` (Coordinator only). Keep `HANDOFF.md` in work branches; omit future `main` SHAs.

## 5. Ordered Next Steps

1. Complete Issue `#41` QA + merge for `feat/cost-efficiency-scripts` (Lane A) and `docs/token-efficiency-and-dedup` (Lane B).
2. Complete remaining `#29` follow-ups: `busy` state & auto-routing to available peers, `peers` `key=value` escaping, first-run `UNACKED` with `--since-now`, and `BRIEF` routed to `all`.
3. Complete `#22` item 19 follow-up: runtime `Step 0` sibling-skill lookup + version/skill `requires.txt` semantics.
4. Optional: run `./install.sh --antigravity --claude --global --link --force` to refresh agent prompt symlinks, and set release `version` in `.claude-plugin/plugin.json` when tagging.
