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

## 2. Current State (as of 2026-12-19 03:20 UTC)

- **Remote:** `https://github.com/llathrop/agent-overwatch` (`main` at `e09ed11`, PRs `#44` & `#45` merged; see `git log -1` for current HEAD).
- **Active lane:** `#42` (`docs/token-efficiency-and-dedup`) — rebased onto `main@e09ed11`, ready for cross-model re-QA.
- **Path-scoped docs checks:** `check_skill_refs.sh` PASS (5/5); `verify_atomic_branch.sh --pre-qa --quiet --check-handoff` exits `3` (`[PRE-QA PASS]`, NOT a merge gate).
- **Baseline suites (`a06a011` + `#41`/`#43` on `e09ed11`):** `test_verify_and_bus`, `test_watch_and_lease`, `test_peer_comms`, `test_install` (610/0 baseline + `#41`/`#43` tests).

## 3. Recently Completed (`#22`, `#23`, `#29`, `#40`, `#41`, `#43` + Issue `#42`)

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
| `#41` / PR `#44` | `2441e98` (`feat/verify-quiet-preqa`) | `verify_atomic_branch.sh --quiet` & `--pre-qa` (exits `3` `[PRE-QA PASS]`, NOT a merge gate) |
| `#43` / PR `#45` | `e09ed11` (`feat/bus-rotate`) | `bus_append.sh --rotate` archival (`status/archive/`, `.pre-rotate.bak`, `0600`, `.gitignore` + `init_workspace.sh`) |
| Issue `#42` | `docs/token-efficiency-and-dedup` (pending QA) | Minified `agent-roles.md` & `coordination-files.md`, `--pre-qa` exit `3` docs, final-HEAD full-suite rule, dedup/cache rules |

## 4. Key Conventions & Portability Notes

- **Multi-Agent & Comms:** Default multi-agent + QA (`model-routing-and-scaling.md`); see `coordination-files.md` §1/§3.4/§4 for dedup, quiescent `--rotate`, and lease renew-per-batch.
- **Zero-Token Gates:** Docs/iter use `--pre-qa --quiet` (exits `3`, NOT a merge gate); script/code diffs MUST run `bash -n`, `shellcheck`, full tests on HEAD (+ `--check-build`).
- **Diff-Only Re-QA:** After `QA HOLD`, QA audits `old_sha..HEAD` and numbered `B1..Bn` fixes only without re-reading unchanged files.
- **Model Routing & Graceful Fallback:** Use Economy/Standard/Frontier (`--require-cross-model-qa`) when available; fall back to default/inherited model if restricted.
- **Portability:** Pure Bash 3.2+ (`no declare -A`, `mapfile`, `${v,,}`, `&>>`). Host notes: uutils 0.10.0 `mkdir` non-atomic; BusyBox `flock` lacks `-w`; `--network none` for `bash:3.2` tests.
- **Escalation & Hygiene:** `HOLD`/`VETO` (`qa-agent` only), `REDIRECT` (Coordinator only). Keep `HANDOFF.md` in work branches; omit future `main` SHAs.

## 5. Ordered Next Steps

1. Complete QA and merge `#42` (`docs/token-efficiency-and-dedup`).
2. Complete remaining `#29` follow-ups: `busy` state & auto-routing to available peers, `peers` `key=value` escaping, first-run `UNACKED` with `--since-now`, and `BRIEF` routed to `all`.
3. Complete `#22` item 19 follow-up: runtime `Step 0` sibling-skill lookup + version/skill `requires.txt` semantics.
4. Optional: run `./install.sh --antigravity --claude --global --link --force` to refresh agent prompt symlinks, and set release `version` in `.claude-plugin/plugin.json` when tagging.
