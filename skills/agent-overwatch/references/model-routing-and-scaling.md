# Model Cost Routing, Graceful Fallback & Parallel Scaling

Guidelines for preserving multi-agent quality, matching model capability to task risk, sharding workers without collisions, starting independent required work immediately, and cutting wasted tokens.

**Multi-Agent Default + Trivial-Only Exception:** Parallel multi-agent execution plus independent read-only QA remain the **default** for all coding, multi-file, and deployment tasks—trending away from multi-agent overwatch degrades quality. Single-agent execution is allowed **ONLY** for trivial 1–2 line typo or doc tweaks with zero code, script, or infra impact.

---

## 1. Model Tiering Matrix

Use cheaper/faster models for mechanical work and reserve frontier models for architecture, hard debugging, and independent QA **when the active platform supports per-agent model selection**. Tiers reflect capability, not vendor:

| Tier | Capability | Assigned Tasks & Roles | Why |
| --- | --- | --- | --- |
| **Economy** | Small, fast, low-cost | File/tree inventories, log filtering, lint/format cleanup, boilerplate test stubs, quick status summaries | High throughput and low cost on deterministic/low-risk ops |
| **Standard** | Balanced general-purpose | Routine `dev-agent` feature slices, unit tests, reference docs, standard `deploy-agent` checklist runs | Balanced reasoning, code fluency, and cost for scoped specs |
| **Frontier** | Strongest reasoning | **Mandatory `qa-agent` overwatch**, security/concurrency reviews, complex `research-agent` root-cause debugging, subtle architecture | Maximizes defect catch rate before merge or runtime mutation |

**Illustrative vendor mapping (map to whatever your runtime offers):** Economy = Claude Haiku / Gemini Flash / Flash-Lite / GPT mini-class; Standard = Claude Sonnet / Gemini Pro / GPT-4o-class; Frontier = Claude Opus / Gemini Pro (high reasoning) / OpenAI o-series.

---

## 2. Graceful Fallback Rule (Mandatory)

Tiered routing is an optimization, **never a blocker**. Immediately fall back to the **default / inherited model** across all agents whenever ANY of these hold:

1. **Tool/Runtime Restriction:** No per-subagent `model` selector, or platform rules require inheriting the parent's model.
2. **User Preference:** The user requests a uniform model for the session.
3. **Quota / Availability:** A tier returns rate-limit/quota exhaustion or is unavailable.

**Fallback Behavior:** Never abort workflows, skip QA, or stall waiting on a specific tier—keep exact role separation (`research-agent`, `dev-agent`, `deploy-agent`, and independent read-only `qa-agent`) on the inherited/default model.

---

## 3. Horizontal Scaling & Collision-Free Sharding

### 3.1 Sharding Patterns

| Work Shape | How to Shard Safely | QA Coverage |
| --- | --- | --- |
| Multi-module feature | One `dev-agent` + dedicated `git worktree` per directory/module (`dev-api`, `dev-ui`, `dev-tests`) | 1 `qa-agent` auditing merged interfaces & per-branch diffs |
| Multi-area codebase audit | Parallel `research-1..N` split by subsystem or question | 1 `qa-agent` cross-checking cited files/assumptions across reports |
| Parallel validation suites | Split unit, integration, lint/typecheck, and build checks across isolated runners | 1 `qa-agent` verifying full command matrix and edge assertions |
| Multi-host / multi-service rollout | One `deploy-agent` per independent host/env **only if** services share no rolling lock or coupled DB migration | QA sized to active rollouts, verifying backups + health via `overwatch_watch.sh` |

### 3.2 Scaling QA to the Review Load

- Scale QA to review load so verification never queues (no fixed ratio; risky diffs need more QA than small doc updates).
- Add a QA agent or split by phase/domain (`qa-plan`, `qa-diff`, `qa-ops`) whenever `RESULT` entries or branches queue for verdicts.
- Two writers **never** share a file or branch; if two lanes need a shared interface file, serialize that contract first (with QA sign-off), then fan out implementation lanes.

---

## 4. Non-Dependent Work Rule

> "Don't wait to do something that must be done in the project. If an agent is busy working on one aspect, and some other aspect doesn't depend on that work, work on it now with a separate agent (or agents)."

Dispatch only **required** independent work—never invent optional or speculative tasks to fill a wait.

| Situation (Lane A busy) | Required work that may start now | Not this |
| --- | --- | --- |
| Long test suite, CI run, or build on branch A | Planned slice B independent of A's result (separate worktree) | Unrequested "nice to have" refactors or extra docs |
| Deploy soak / health observation window | QA audit of finished sibling branch; next planned slice on other files/hosts | Out-of-scope features |
| Research on question X | Implementation of already-approved unrelated plan Y | Coding parts dependent on X's answer |
| Waiting for user confirmation | Planned local work unaffected by the decision | Guessing the user's answer and building on it |

**Guardrails:** Never mutate the same runtime target, branch, or files under active validation in Lane A; never merge without `qa-agent` `QA APPROVE`; if nothing independent remains, waiting is right.

---

## 5. Usage & Budget Awareness

1. **When the runtime exposes usage or spend numbers**, read them at batch boundaries and before launching new lanes.
2. **Warn the user as limits approach** (~75% and ~90%), stating the current figure and active lanes so the user can choose what to stop.
3. **If no usage numbers exist, ignore this section:** do not guess tokens, estimate spend, or throttle parallelism on a hunch.
4. **On HTTP 429 / rate limit:** pause instead of retry-looping; record running lanes, `branch@SHA`, pending verdicts, and next step in `HANDOFF.md`, then resume later or fall back per §2.
5. **Optional bus entry:** `scripts/bus_append.sh --type USAGE` with figure and source (e.g., `weekly limit 76% per /usage`).

---

## 6. Token & Model Cost Efficiency (Retaining Core Safety)

Safety gates never drop; cut token burn with six concrete discipline rules:

1. **Lazy-Load References & Prompt-Cache Hygiene:** Place static role/repo instructions at the top of subagent briefs (before variable task inputs) so prompt caches hit across workers, and point workers only to the `references/*.md` files needed for their phase via `MANDATORY:` pointers.
2. **Single Cross-Model QA Rule:** With >= 2 models, Model A authors/deploys and Model B runs **one** independent read-only QA audit (`verify_atomic_branch.sh --require-cross-model-qa --author-model <model>`). Reserve dual-model QA for high-blast-radius irreversible production cutovers; fall back to §2 single-model independent QA when constrained.
3. **Path-Scoped Iteration vs. Final Pre-QA Gates:** Run deterministic gates *before* waking Frontier QA, and pass `--pre-qa --quiet` to `verify_atomic_branch.sh` so passing runs don't bloat history (`--pre-qa` exits `3` on local-hygiene pass `[PRE-QA PASS]` and is **NOT a merge gate**):
   - **Docs-only diffs & iteration:** Run path-scoped checks (`scripts/check_skill_refs.sh` + `scripts/verify_atomic_branch.sh --pre-qa --quiet`; skip unrelated script/integration suites).
   - **Script/code diffs (final HEAD):** Path-scoped tests apply only during iteration; before requesting `QA APPROVE`, any script or code diff **MUST** run `bash -n`, `shellcheck`, and the **full test suite** on final `HEAD` (plus `./install.sh --check-build` if `agents/*.md` changed) with `verify_atomic_branch.sh --pre-qa --quiet --check-handoff`.
   - **Infra/deploy diffs:** `sha256sum` artifact checks + `--dry-run` / config syntax checks.
4. **Diff-Only Incremental Re-QA & Output Hygiene:** Pass `file:line` or `status/evidence/<id>.log` paths instead of raw terminal walls. After `QA HOLD`, QA audits `git diff <old_sha>..<new_sha>`, numbered `B1..Bn` fixes, and fresh final-HEAD gate outputs rather than re-reading unchanged files.
5. **Control/Audit Deduplication & Lease Hygiene:** Keep 1-line `peer_msg.sh --compact` wakes, archive quiescent bus entries via `bus_append.sh --rotate` (only when no lane awaits merge), and `claim` `coordinator_lease.sh` once per session then `renew` at each batch boundary (and at least once per TTL) per `coordination-files.md` §1, §3.4, §4.
6. **Risk-Proportional Ceremony & Compact Batching:** Skip deploy ceremony (`references/deployment-discipline.md`) on read-only/code-only branches; batch tightly coupled small edits into one cohesive atomic branch instead of separate QA cycles.
