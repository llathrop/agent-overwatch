# HANDOFF — Agent Overwatch

> Caps: <=150 lines (fail >160), <=200 chars per line or table cell. Detail goes to local `AGENT_BUS.md` (`scripts/bus_append.sh`) and `status/evidence/`.

## 1. System / Architecture Summary

Cross-platform multi-agent workflow skill: parallel lanes, mandatory independent read-only QA, atomic Git/GitHub branching, Two-Plane comms, and phase-gated deploy discipline.

- **Root files:** `README.md`, `install.sh` (`--build`, `--check-build`, `--link`, `--uninstall`, `requires.txt` check), `plugin.json`, `.claude-plugin/{plugin,marketplace}.json`, `.gitignore`.
- **Roles & Dist:** `agents/{qa,dev,deploy,research}-agent.md` -> `dist/{claude,antigravity,codex}/agents/` (via `./install.sh --build`).
- **Skill (`skills/agent-overwatch/`):** `SKILL.md`, 5 `references/` (`agent-roles`, `coordination-files`, `deployment-discipline`, `git-and-github-workflow`, `model-routing-and-scaling`).
- **Templates (5):** `HANDOFF`, `SUBDIR_HANDOFF`, `AGENT_BUS`, `QA_CHECKLIST`, `PHASE_PROGRESS`.
- **Scripts (7):** `bus_append`, `check_skill_refs`, `coordinator_lease`, `init_workspace`, `overwatch_watch`, `peer_msg`, `verify_atomic_branch`.
- **Local coordination (git-ignored):** `AGENT_BUS.md`, `status/peer_comms.jsonl`, `status/evidence/`, `status/coordinator.lease`, `.overwatch/watch.state`.

## 2. Current State (as of 2026-12-01 01:00 UTC)

- **Remote:** `https://github.com/llathrop/agent-overwatch` (`main`; see `git log -1` for current HEAD).
- **Active branch:** `feat/agents-installer-sync` (Lane C for `#22`/`#23` — awaiting QA audit and merge).
- **Static & build checks:** `./install.sh --check-build` OK; `check_skill_refs.sh` PASS (5/5); `bash -n` & `shellcheck` PASS on `install.sh`, `scripts/*.sh`, `tests/*.sh`.
- **Test suites:** `test_verify_and_bus.sh` 77/0; `test_peer_comms.sh` 115/0; `test_install.sh` 155/0.
- **Known test gap:** `test_watch_and_lease.sh` 164/1 (line 498 checks legacy `HANDOFF.template.md` size-cap wording).

## 3. Recently Completed (`#22` & `#23` + Prior Batches)

| Batch / PR | Branch / Commit | Delivered |
|---|---|---|
| `#3`–`#20` | `main` history | Atomic gate (`verify_atomic_branch.sh`), `bus_append.sh`, `coordinator_lease.sh`, `overwatch_watch.sh`, `--link`/`--build`, Antigravity `tools:` |
| `#16`–`#20` | `main` history | QA logic/direction-only boundary, per-subagent model tiering authorization, no circular `HANDOFF.md` merge branches |
| `#22`/`#23` Lane A | `240b226` (`feat/peer-comms-and-hardening`) | Two-Plane `peer_msg.sh` (`status/peer_comms.jsonl` & `--tmp` 0700/0600, awk fallback), `bus_append.sh --model` & rollback |
| `#22`/`#23` Lane A | `240b226` (`feat/peer-comms-and-hardening`) | `coordinator_lease.sh --model`/`--runtime`; `overwatch_watch.sh --peer-comms`, streak, redaction; `--require-cross-model-qa` & `--check-handoff` |
| `#22`/`#23` Lane B | `2ce41a4` (`feat/phase-discipline-cross-model-efficiency`) | `deployment-discipline.md` (9-phase pipeline, 4-part contract, target locks, Facts Fences, silent-death recovery), `PHASE_PROGRESS.template.md` |
| `#22`/`#23` Lane B | `2ce41a4` (`feat/phase-discipline-cross-model-efficiency`) | `check_skill_refs.sh`, cross-model QA, Graceful Fallback, zero-token gates, diff-only Re-QA, optional `requires.txt` / `skills_used` |
| `#22`/`#23` Lane C | `feat/agents-installer-sync` (merge pending) | Updated `agents/{qa,dev,deploy,research}-agent.md` + rebuilt `dist/`; `install.sh` `requires.txt` check; `tests/test_install.sh`; `HANDOFF.md` sync |

## 4. Key Conventions & Portability Notes

- **Two-Plane Comms:** Control plane uses native messaging or `peer_msg.sh --compact`; audit plane uses `bus_append.sh --model --ref auto` + `status/evidence/<id>.log`.
- **Zero-Token Gates:** Run `bash -n`, `shellcheck`, `check_skill_refs.sh`, `verify_atomic_branch.sh --check-handoff`, `--check-build`, and tests before waking QA.
- **Diff-Only Re-QA:** After `QA HOLD`, QA audits `old_sha..HEAD` and numbered `B1..Bn` fixes only without re-reading unchanged files.
- **Model Routing & Graceful Fallback:** Use Economy/Standard/Frontier (`--require-cross-model-qa`) when available; fall back to default/inherited model if restricted.
- **Portability:** Pure Bash 3.2+ (`no declare -A`, `mapfile`, `${v,,}`, `&>>`). Host notes: uutils 0.10.0 `mkdir` non-atomic; BusyBox `flock` lacks `-w`.
- **Docker compatibility tests:** Pass `--network none` for `bash:3.2` container tests so ephemeral `veth`/bridge interfaces do not flap.
- **Escalation & Hygiene:** `HOLD`/`VETO` (`qa-agent` only), `REDIRECT` (Coordinator only). Keep `HANDOFF.md` in work branches; omit future `main` SHAs.

## 5. Ordered Next Steps

1. Run QA audit on `feat/agents-installer-sync` (`--require-cross-model-qa`) and merge to `main`.
2. Optional follow-up `fix/` branch: align `tests/test_watch_and_lease.sh:498` with the updated `HANDOFF.template.md` size-cap wording (`164/1` -> `165/0`).
3. Optional: set release `version` in `.claude-plugin/plugin.json` when tagging.
