#!/usr/bin/env bash
set -euo pipefail

# -----------------------------------------------------------------------------
# Agent Overwatch — Pre-Merge Atomic Branch Gate
# Usage: verify_atomic_branch.sh [--repo DIR] [--base main|master] [--qa-file PATH]
#        [--allow-external-qa] [--pre-qa] [--quiet] [--max-files N] [--help]
# -----------------------------------------------------------------------------

REPO_DIR="."
BASE_BRANCH=""
QA_FILE=""
ALLOW_EXTERNAL_QA=false
ALLOW_BUS_ONLY_DEPRECATED=false
MAX_FILES=25
ERRORS=0
REQUIRE_CROSS_MODEL_QA=false
AUTHOR_MODEL=""
CHECK_HANDOFF=false
QUIET=false
PRE_QA=false

show_help() {
  cat <<'EOF'
Agent Overwatch — Pre-Merge Atomic Branch Gate

Verifies that a git branch adheres to atomic branching discipline, has a clean
working tree, contains zero accidental secrets (in the final files AND in the
lines added by every commit on the branch), and carries a QA APPROVE verdict
bound to the current branch and HEAD commit.

QA verdict format (one header line in the ledger, written by QA via bus_append.sh):
  ### [YYYY-MM-DD HH:MM:SS UTC] <qa-role> -> <to> | QA APPROVE <branch>@<sha12> <subject>
  ### [YYYY-MM-DD HH:MM:SS UTC] <qa-role> -> <to> | QA HOLD <branch>@<sha12> <subject>
The author (<qa-role>) must contain "qa". The latest verdict for the current
branch wins; its SHA (prefix >= 7 chars) must match HEAD.

Usage:
  verify_atomic_branch.sh [OPTIONS]

Options:
  --repo DIR            Git repository root directory (default: ".")
  --base BRANCH         Target base branch for comparison (default: auto-detected main or master)
  --qa-file PATH        Path to coordination ledger / audit file to verify for QA approval
  --allow-external-qa   QA sign-off lives outside the ledger (native board / PR review):
                        a missing ledger or missing matching verdict is a WARN, not a FAIL.
                        A HOLD or stale verdict for this branch in the ledger still FAILs.
  --allow-bus-only      Deprecated alias for --allow-external-qa
  --max-files N         Threshold for changed files warning on atomic scope (default: 25)
  --require-cross-model-qa
                        Fail if the QA reviewer's model equals the author's model
                        (same family). Needs both models (from [model=...] headers,
                        --author-model, a RESULT header, or the lease). If either
                        model is unknown it WARNs and does not block.
  --author-model MODEL  The author's model, for --require-cross-model-qa.
  --check-handoff       Check HANDOFF.md mechanical caps (also runs automatically
                        when HANDOFF.md is in the branch diff): FAIL if > 160 lines
                        or any non-table line / table cell > 200 chars; WARN > 150.
  --pre-qa              Run branch isolation, clean tree, diff scope, secret scan,
                        and --check-handoff (if requested/in diff), skipping ONLY the
                        QA verdict check (for dev pre-QA verification). NOT a merge
                        gate: exits 3 on local-checks pass so 'verify --pre-qa && merge'
                        cannot accidentally pass. Cannot be combined with
                        --require-cross-model-qa (exit 2).
  -q, --quiet           On pass (0 failures), print a concise 1-line summary
                        instead of banners. Safety [WARN] and all [FAIL] lines still
                        print to stderr.
  -h, --help            Show this help message and exit

Exit Codes:
  0: All hard pre-merge gates passed (including QA APPROVE or --allow-external-qa).
  1: Hard failure (on main/master, dirty working tree, secret scan match,
     missing/stale/HOLD QA verdict, or bad arguments).
  2: Incompatible options (e.g., --pre-qa combined with --require-cross-model-qa).
  3: Pre-QA local hygiene checks passed (--pre-qa only). NOT a merge gate; QA APPROVE
     for HEAD is still required before merge.
EOF
}

# Require a non-empty value for options that take an argument (safe under set -u)
need_arg() {
  local opt="$1"
  shift
  if [[ $# -lt 1 || -z "$1" || "$1" == --* ]]; then
    echo "[ERROR] Option ${opt} requires a value." >&2
    echo "Run '$0 --help' for usage." >&2
    exit 1
  fi
}

# Parse command line options
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      show_help
      exit 0
      ;;
    --repo)
      need_arg "$@"
      REPO_DIR="$2"
      shift 2
      ;;
    --base)
      need_arg "$@"
      BASE_BRANCH="$2"
      shift 2
      ;;
    --qa-file)
      need_arg "$@"
      QA_FILE="$2"
      shift 2
      ;;
    --allow-external-qa)
      ALLOW_EXTERNAL_QA=true
      shift
      ;;
    --require-cross-model-qa)
      REQUIRE_CROSS_MODEL_QA=true
      shift
      ;;
    --author-model)
      need_arg "$@"
      AUTHOR_MODEL="$2"
      shift 2
      ;;
    --check-handoff)
      CHECK_HANDOFF=true
      shift
      ;;
    --pre-qa)
      PRE_QA=true
      shift
      ;;
    -q|--quiet)
      QUIET=true
      shift
      ;;
    --allow-bus-only)
      ALLOW_BUS_ONLY_DEPRECATED=true
      ALLOW_EXTERNAL_QA=true
      shift
      ;;
    --max-files)
      need_arg "$@"
      if [[ ! "$2" =~ ^[0-9]+$ ]]; then
        echo "[ERROR] --max-files requires a non-negative integer (got: $2)" >&2
        exit 1
      fi
      MAX_FILES="$2"
      shift 2
      ;;
    -*)
      echo "[ERROR] Unknown option: $1" >&2
      echo "Run '$0 --help' for usage." >&2
      exit 1
      ;;
    *)
      echo "[ERROR] Unexpected positional argument: $1" >&2
      echo "Run '$0 --help' for usage." >&2
      exit 1
      ;;
  esac
done

if [[ "$PRE_QA" == true && "$REQUIRE_CROSS_MODEL_QA" == true ]]; then
  echo "[ERROR] --pre-qa cannot be combined with --require-cross-model-qa (cross-model QA cannot be bypassed)." >&2
  exit 2
fi

qlog() {
  if [[ "$QUIET" != true ]]; then
    printf '%s\n' "$*"
  fi
}

qpass() {
  if [[ "$PRE_QA" == true ]]; then
    qlog "[OK] $*"
  else
    qlog "[PASS] $*"
  fi
}

if [[ "$ALLOW_BUS_ONLY_DEPRECATED" == true && "$QUIET" != true ]]; then
  echo "[WARN] --allow-bus-only is deprecated; use --allow-external-qa." >&2
fi

# Resolve absolute repo directory
if [[ ! -d "$REPO_DIR" ]]; then
  echo "[FAIL] Repository directory does not exist: $REPO_DIR" >&2
  exit 1
fi
REPO_DIR="$(cd "$REPO_DIR" && pwd)"

qlog "================================================================="
qlog "Agent Overwatch — Verifying Atomic Branch Pre-Merge Gates"
qlog "  Repository:  ${REPO_DIR}"
qlog "================================================================="

# -----------------------------------------------------------------------------
# Gate 1: Git Repository & Branch Refusal
# -----------------------------------------------------------------------------
if ! git -C "$REPO_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "[FAIL] Not inside a valid Git work tree: ${REPO_DIR}" >&2
  exit 1
fi

CURRENT_BRANCH="$(git -C "$REPO_DIR" symbolic-ref --short HEAD 2>/dev/null || git -C "$REPO_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "HEAD")"

if [[ -z "$CURRENT_BRANCH" || "$CURRENT_BRANCH" == "HEAD" ]]; then
  echo "[FAIL] Git repository is in detached HEAD state. Please switch to an atomic branch." >&2
  ERRORS=$((ERRORS + 1))
elif [[ "$CURRENT_BRANCH" == "main" || "$CURRENT_BRANCH" == "master" ]]; then
  echo "[FAIL] Current branch is '${CURRENT_BRANCH}'. Direct commits or unbranched work on protected base branch are forbidden!" >&2
  echo "[INFO] Create and checkout an atomic feature/fix branch: git checkout -b feat/<topic>" >&2
  ERRORS=$((ERRORS + 1))
else
  qpass "Active branch: '${CURRENT_BRANCH}' (branching isolation confirmed)"
fi

# -----------------------------------------------------------------------------
# Gate 2: Clean Working Tree
# -----------------------------------------------------------------------------
STATUS_DIRTY="$(git -C "$REPO_DIR" status --porcelain 2>/dev/null || true)"
if [[ -n "$STATUS_DIRTY" ]]; then
  echo "[FAIL] Working tree is dirty. Uncommitted changes detected:" >&2
  git -C "$REPO_DIR" status --short >&2
  echo "[INFO] Commit or stash all changes before running pre-merge verification." >&2
  ERRORS=$((ERRORS + 1))
else
  qpass "Working tree is clean (no uncommitted or untracked changes)"
fi

# -----------------------------------------------------------------------------
# Gate 3: Base Branch Detection & Diff Size / Commit Count
# -----------------------------------------------------------------------------
if [[ -z "$BASE_BRANCH" ]]; then
  if git -C "$REPO_DIR" show-ref --verify --quiet refs/heads/main || git -C "$REPO_DIR" show-ref --verify --quiet refs/remotes/origin/main; then
    BASE_BRANCH="main"
  elif git -C "$REPO_DIR" show-ref --verify --quiet refs/heads/master || git -C "$REPO_DIR" show-ref --verify --quiet refs/remotes/origin/master; then
    BASE_BRANCH="master"
  else
    BASE_BRANCH="main"
  fi
fi

# Check if current branch equals base branch
if [[ "$CURRENT_BRANCH" == "$BASE_BRANCH" ]]; then
  echo "[FAIL] Current branch cannot be identical to target base branch '${BASE_BRANCH}'." >&2
  ERRORS=$((ERRORS + 1))
fi

# Resolve merge base
MERGE_BASE=""
BASE_FOUND=false
if git -C "$REPO_DIR" rev-parse --verify --quiet "$BASE_BRANCH" >/dev/null 2>&1; then
  MERGE_BASE="$(git -C "$REPO_DIR" merge-base HEAD "$BASE_BRANCH" 2>/dev/null || true)"
elif git -C "$REPO_DIR" rev-parse --verify --quiet "origin/$BASE_BRANCH" >/dev/null 2>&1; then
  MERGE_BASE="$(git -C "$REPO_DIR" merge-base HEAD "origin/$BASE_BRANCH" 2>/dev/null || true)"
fi

if [[ -n "$MERGE_BASE" ]]; then
  BASE_FOUND=true
else
  # Fallback: if base branch doesn't exist yet, compare with root commit
  MERGE_BASE="$(git -C "$REPO_DIR" rev-list --max-parents=0 HEAD 2>/dev/null | head -n 1 || true)"
fi

COMMIT_COUNT=0
DIFF_SUMMARY=""
CHANGED_FILES=""
FILE_COUNT=0

if [[ -n "$MERGE_BASE" ]]; then
  COMMIT_COUNT="$(git -C "$REPO_DIR" rev-list --count "${MERGE_BASE}..HEAD" 2>/dev/null || echo "0")"
  DIFF_SUMMARY="$(git -C "$REPO_DIR" diff --shortstat "${MERGE_BASE}"...HEAD 2>/dev/null || echo "")"
  CHANGED_FILES="$(git -C "$REPO_DIR" diff --name-only --diff-filter=ACMRT "${MERGE_BASE}"...HEAD 2>/dev/null || true)"
  if [[ -n "$CHANGED_FILES" ]]; then
    FILE_COUNT="$(echo "$CHANGED_FILES" | grep -c . || echo "0")"
  fi
fi

qlog "[INFO] Base branch: '${BASE_BRANCH}' (merge-base: ${MERGE_BASE:-none})"
qlog "[INFO] Commits on branch: ${COMMIT_COUNT}"
qlog "[INFO] Diff summary: ${DIFF_SUMMARY:-no file modifications}"
qlog "[INFO] Files modified: ${FILE_COUNT}"

if [[ "$FILE_COUNT" -gt "$MAX_FILES" ]]; then
  qlog "[WARN] Branch modifies ${FILE_COUNT} files, exceeding atomic threshold (${MAX_FILES})."
  qlog "       Consider breaking this branch into smaller, independently testable slices."
elif [[ "$FILE_COUNT" -eq 0 && "$COMMIT_COUNT" -gt 0 ]]; then
  qlog "[WARN] Commits exist on branch but no file diff against base '${BASE_BRANCH}'."
else
  qpass "Branch diff scope is within atomic limits (${FILE_COUNT} files)."
fi

# -----------------------------------------------------------------------------
# Secret pattern library (shared shape with bus_append.sh).
# Matched CONTENT is NEVER printed: only locations and pattern names.
# Regexes are written so this file does not match itself.
# -----------------------------------------------------------------------------
SECRET_NAMES=(
  "Private Key Block"
  "OpenSSH Private Key"
  "Tailscale Auth Key"
  "GitHub Classic PAT"
  "GitHub Fine-Grained PAT"
  "OpenAI/Anthropic API Key"
  "AWS Access Key ID"
  "Slack Token"
)
SECRET_REGEXES=(
  'BEGIN[[:space:]]+([A-Za-z0-9_-]+[[:space:]]+)?PRIVATE KEY'
  '-----BEGIN[[:space:]]OPENSSH[[:space:]]PRIVATE[[:space:]]KEY'
  'tskey-auth-[a-zA-Z0-9_-]+'
  'ghp_[a-zA-Z0-9]{20,}'
  'github_pat_[a-zA-Z0-9_]{20,}'
  'sk-[a-zA-Z0-9_-]{20,}'
  'AKIA[0-9A-Z]{16}'
  'xox[baprs]-[A-Za-z0-9-]{10,}'
)
PW_NAME="Hardcoded Password/Secret Assignment"
PW_REGEX='(PASSWORD|PASSWD|SECRET_KEY|API_SECRET)[[:space:]]*[:=][[:space:]]*["'\''][^"'\'' ]{8,}["'\'']'
PW_PLACEHOLDER='(\{\{|\}\}|<.*>|TODO|CHANGEME|example|placeholder|dummy|sample|your_|default|none|null|false|true)'

# secret_hits FILE -> prints "<line>\t<pattern name>" for every hit (never content)
secret_hits() {
  local f="$1" i n
  for i in "${!SECRET_REGEXES[@]}"; do
    while IFS= read -r n; do
      [[ -n "$n" ]] && printf '%s\t%s\n' "$n" "${SECRET_NAMES[$i]}"
    done < <(grep -I -n -E -e "${SECRET_REGEXES[$i]}" -- "$f" 2>/dev/null | cut -d: -f1 || true)
  done
  while IFS= read -r n; do
    [[ -n "$n" ]] && printf '%s\t%s\n' "$n" "$PW_NAME"
  done < <(grep -I -n -E -e "$PW_REGEX" -- "$f" 2>/dev/null | grep -viE -e "$PW_PLACEHOLDER" | cut -d: -f1 || true)
}

SCAN_TMP="$(mktemp -d)"
trap 'rm -rf "$SCAN_TMP"' EXIT

# -----------------------------------------------------------------------------
# Gate 4: Secret Scanning (final changed files + every commit's added lines)
# -----------------------------------------------------------------------------
qlog "-----------------------------------------------------------------"
qlog "[SCAN] Scanning changed files and branch history for accidental secret patterns..."
SECRET_HITS=0

# 4a. Final contents of changed files (or all tracked files if no diff list)
FILES_TO_SCAN=()
if [[ -n "$CHANGED_FILES" ]]; then
  while IFS= read -r f; do
    [[ -n "$f" ]] && FILES_TO_SCAN+=("$f")
  done <<< "$CHANGED_FILES"
else
  while IFS= read -r f; do
    [[ -n "$f" ]] && FILES_TO_SCAN+=("$f")
  done < <(git -C "$REPO_DIR" ls-files 2>/dev/null || true)
fi

for f in "${FILES_TO_SCAN[@]+"${FILES_TO_SCAN[@]}"}"; do
  [[ -f "$REPO_DIR/$f" ]] || continue
  while IFS=$'\t' read -r lnum pname; do
    [[ -n "$lnum" ]] || continue
    echo "[FAIL] Secret pattern matched: ${f}:${lnum} (Pattern: ${pname})" >&2
    SECRET_HITS=$((SECRET_HITS + 1))
  done < <(secret_hits "$REPO_DIR/$f")
done

# 4b. Lines added by every commit on the branch (catches add-then-delete)
if [[ "$BASE_FOUND" == true ]]; then
  HISTORY_RANGE="${MERGE_BASE}..HEAD"
else
  HISTORY_RANGE="HEAD"
fi
HISTORY_COMMITS="$(git -C "$REPO_DIR" rev-list --reverse "$HISTORY_RANGE" 2>/dev/null || true)"
HISTORY_COUNT=0
while IFS= read -r sha; do
  [[ -n "$sha" ]] || continue
  HISTORY_COUNT=$((HISTORY_COUNT + 1))
  content="$SCAN_TMP/added.txt"
  names="$SCAN_TMP/added.files"
  : > "$content"
  : > "$names"
  git -C "$REPO_DIR" show --format= -p --unified=0 --no-color --no-ext-diff --no-textconv \
      -m --first-parent "$sha" 2>/dev/null \
    | awk -v cf="$content" -v ff="$names" '
        /^diff --git / { hdr = 1; file = ""; next }
        hdr && /^\+\+\+ / { f = substr($0, 5); if (f ~ /^b\//) f = substr(f, 3); file = f; hdr = 0; next }
        /^@@/ { hdr = 0; next }
        !hdr && /^\+/ { print substr($0, 2) > cf; print file > ff }
      ' || true
  [[ -s "$content" ]] || continue
  while IFS=$'\t' read -r hfile pname; do
    [[ -n "$pname" ]] || continue
    echo "[FAIL] Secret pattern in branch history: commit ${sha:0:12} file ${hfile} (Pattern: ${pname})" >&2
    SECRET_HITS=$((SECRET_HITS + 1))
  done < <(
    secret_hits "$content" | while IFS=$'\t' read -r lnum pname; do
      printf '%s\t%s\n' "$(sed -n "${lnum}p" "$names")" "$pname"
    done | sort -u
  )
done <<< "$HISTORY_COMMITS"
qlog "[INFO] History scan covered ${HISTORY_COUNT} commit(s) in ${HISTORY_RANGE}"

if [[ "$SECRET_HITS" -gt 0 ]]; then
  echo "[FAIL] Secret scan detected ${SECRET_HITS} potential credential leak(s)!" >&2
  echo "[INFO] Strip all credentials, rotate any exposed secret, and rewrite the branch history (deleting the line in a later commit is NOT enough)." >&2
  ERRORS=$((ERRORS + 1))
else
  qpass "Secret hygiene clean: no credential patterns in changed files or branch history."
fi

# -----------------------------------------------------------------------------
# Gate 5: QA Approval Check (verdict bound to <branch>@<sha>)
# -----------------------------------------------------------------------------
HEAD_SHA="$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || echo "")"
QA_SUMMARY="unknown"

# bash 3.2-safe lowercase (no ${var,,})
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

if [[ "$PRE_QA" == true ]]; then
  qlog "-----------------------------------------------------------------"
  qlog "[QA] Pre-QA mode (--pre-qa): skipping QA verdict check (NOT a merge gate)."
  QA_SUMMARY="pre-qa"
else
  qlog "-----------------------------------------------------------------"
  qlog "[QA] Checking for a QA verdict bound to '${CURRENT_BRANCH}' at HEAD..."

  qa_missing() {
    # $1 = reason. FAIL unless --allow-external-qa was given explicitly.
    if [[ "$ALLOW_EXTERNAL_QA" == true ]]; then
      echo "[WARN] $1" >&2
      echo "[WARN] --allow-external-qa given: QA sign-off is assumed to live on an external board / PR review. Confirm it covers ${CURRENT_BRANCH}@${HEAD_SHA:0:12} before merge." >&2
      QA_SUMMARY="external-qa"
    else
      echo "[FAIL] $1" >&2
      echo "       QA must append: QA APPROVE ${CURRENT_BRANCH}@${HEAD_SHA:0:12} (via bus_append.sh), or pass --allow-external-qa if sign-off lives elsewhere." >&2
      ERRORS=$((ERRORS + 1))
    fi
  }

  TARGET_QA_FILE=""
  QA_FILE_ERROR=false
  if [[ -n "$QA_FILE" ]]; then
    if [[ -f "$QA_FILE" ]]; then
      TARGET_QA_FILE="$QA_FILE"
    elif [[ -f "$REPO_DIR/$QA_FILE" ]]; then
      TARGET_QA_FILE="$REPO_DIR/$QA_FILE"
    else
      echo "[FAIL] Specified QA file does not exist: $QA_FILE" >&2
      ERRORS=$((ERRORS + 1))
      QA_FILE_ERROR=true
    fi
  elif [[ -f "$REPO_DIR/QA_BUS.md" ]]; then
    TARGET_QA_FILE="$REPO_DIR/QA_BUS.md"
  elif [[ -f "$REPO_DIR/AGENT_BUS.md" ]]; then
    TARGET_QA_FILE="$REPO_DIR/AGENT_BUS.md"
  fi

  VERDICT_RE='^###[[:space:]]+\[[^]]*\][[:space:]]+([^>|]+)[[:space:]]+->[^|]*\|[[:space:]]*QA[[:space:]]+(APPROVE|HOLD)[[:space:]]+([^[:space:]]+)@([0-9a-fA-F]{7,40})([[:space:]]|$)'
  LEGACY_RE='^###[[:space:]].*\|[[:space:]]*(QA[[:space:]]+)?(APPROVE|APPROVED|HOLD)([[:space:]]|$)'

  if [[ "$QA_FILE_ERROR" == true ]]; then
    :
  elif [[ -z "$TARGET_QA_FILE" ]]; then
    qa_missing "No QA ledger found (no --qa-file, QA_BUS.md or AGENT_BUS.md)."
  else
    QA_BASENAME="$(basename "$TARGET_QA_FILE")"
    LAST_KIND=""
    LAST_SHA=""
    LAST_LINE=""
    LAST_AUTHOR=""
    LAST_QA_MODEL=""
    IGNORED_NON_QA=0
    LEGACY_COUNT=0
    lineno=0
    # Extract a "[model=X]" marker from a header author/field (empty if absent).
    extract_model() { # $1 = text
      if [[ "$1" =~ \[model=([A-Za-z0-9._:/-]+)\] ]]; then printf '%s' "${BASH_REMATCH[1]}"; fi
    }
    while IFS= read -r line || [[ -n "$line" ]]; do
      lineno=$((lineno + 1))
      [[ "$line" == "###"* ]] || continue
      if [[ "$line" =~ $VERDICT_RE ]]; then
        author="${BASH_REMATCH[1]}"
        author="${author%"${author##*[![:space:]]}"}"
        kind="${BASH_REMATCH[2]}"
        vbranch="${BASH_REMATCH[3]}"
        vsha="${BASH_REMATCH[4]}"
        [[ "$vbranch" == "$CURRENT_BRANCH" ]] || continue
        # The author field may carry a "[model=X]" marker (bus_append.sh --model).
        vmodel="$(extract_model "$author")"
        author="${author%%\[model=*}"
        author="${author%"${author##*[![:space:]]}"}"
        author_lc="$(lower "$author")"
        if [[ "$author_lc" != *qa* ]]; then
          IGNORED_NON_QA=$((IGNORED_NON_QA + 1))
          echo "[WARN] Ignoring ${QA_BASENAME}:${lineno}: verdict author '${author}' is not a QA role (must contain 'qa')." >&2
          continue
        fi
        LAST_KIND="$kind"
        LAST_SHA="$(lower "$vsha")"
        LAST_LINE="$lineno"
        LAST_AUTHOR="$author"
        LAST_QA_MODEL="$vmodel"
      elif [[ "$line" =~ $LEGACY_RE ]]; then
        LEGACY_COUNT=$((LEGACY_COUNT + 1))
      fi
    done < "$TARGET_QA_FILE"

    if [[ "$LEGACY_COUNT" -gt 0 ]]; then
      qlog "[INFO] ${LEGACY_COUNT} legacy verdict line(s) without <branch>@<sha> in ${QA_BASENAME} were ignored."
    fi

    if [[ -z "$LAST_KIND" ]]; then
      qa_missing "No QA verdict bound to branch '${CURRENT_BRANCH}' found in ${QA_BASENAME}."
    elif [[ "$LAST_KIND" == "HOLD" ]]; then
      echo "[FAIL] Latest QA verdict for '${CURRENT_BRANCH}' (${QA_BASENAME}:${LAST_LINE}, by ${LAST_AUTHOR}) is HOLD @${LAST_SHA}." >&2
      echo "       Merge blocked until defects are resolved and QA emits a new APPROVE for HEAD." >&2
      ERRORS=$((ERRORS + 1))
    elif [[ -n "$HEAD_SHA" && "$HEAD_SHA" == "$LAST_SHA"* ]]; then
      qlog "[PASS] QA APPROVE for ${CURRENT_BRANCH}@${LAST_SHA} matches HEAD (${QA_BASENAME}:${LAST_LINE}, by ${LAST_AUTHOR})."
      QA_SUMMARY="qa-approved"
    else
      if git -C "$REPO_DIR" merge-base --is-ancestor "$LAST_SHA" HEAD >/dev/null 2>&1; then
        NEW_COMMITS="$(git -C "$REPO_DIR" rev-list --count "${LAST_SHA}..HEAD" 2>/dev/null || echo "?")"
        echo "[FAIL] QA APPROVE (${QA_BASENAME}:${LAST_LINE}) covers ${CURRENT_BRANCH}@${LAST_SHA}, but HEAD is ${HEAD_SHA:0:12} (${NEW_COMMITS} newer commit(s)): re-review needed for new commits." >&2
      else
        echo "[FAIL] QA APPROVE (${QA_BASENAME}:${LAST_LINE}) covers ${CURRENT_BRANCH}@${LAST_SHA}, which is not an ancestor of HEAD ${HEAD_SHA:0:12} (history rewritten?): re-review needed for new commits." >&2
      fi
      ERRORS=$((ERRORS + 1))
    fi
  fi

  # ---------------------------------------------------------------------------
  # Gate 6: Cross-model QA (optional, --require-cross-model-qa)
  #
  # A zero-token pre-QA gate: if the QA reviewer's model equals the author's model
  # (same model family/name), the review was NOT independent across models. Only
  # blocks when BOTH models are known; otherwise WARN (single-model fallback).
  # ---------------------------------------------------------------------------
  # Compare two model strings by family: case-insensitive, ignoring a trailing
  # -YYYYMMDD date and version suffixes, so "claude-opus" ~ "claude-opus-4-8".
  model_family() { # $1 = model id -> normalized family token
    local m
    m="$(lower "$1")"
    m="${m%%@*}"                 # drop any registry/@tag
    m="$(printf '%s' "$m" | sed -E 's/-[0-9]{6,8}$//')"   # drop trailing date
    m="$(printf '%s' "$m" | sed -E 's/[._/:-]+/-/g')"     # normalize separators
    # Keep vendor + first two name tokens (e.g. claude-opus) as the family.
    printf '%s' "$m" | awk -F- '{ if (NF>=2) print $1"-"$2; else print $1 }'
  }

  if [[ "$REQUIRE_CROSS_MODEL_QA" == true ]]; then
    qlog "-----------------------------------------------------------------"
    qlog "[QA] Cross-model QA check (--require-cross-model-qa)..."
    QA_MODEL="${LAST_QA_MODEL:-}"
    A_MODEL="$AUTHOR_MODEL"
    # Fall back to a RESULT header model (this branch) or the lease model.
    if [[ -z "$A_MODEL" && -n "$TARGET_QA_FILE" && -f "$TARGET_QA_FILE" ]]; then
      RES_RE='^###[[:space:]]+\[[^]]*\][[:space:]]+([^>|]*\[model=[A-Za-z0-9._:/-]+\][^>|]*)[[:space:]]+->[^|]*\|[[:space:]]*RESULT[[:space:]]+([^[:space:]]+)@([0-9a-fA-F]{7,40})([[:space:]]|$)'
      while IFS= read -r rline || [[ -n "$rline" ]]; do
        [[ "$rline" == "###"* ]] || continue
        if [[ "$rline" =~ $RES_RE ]]; then
          rbranch="${BASH_REMATCH[2]}"
          [[ "$rbranch" == "$CURRENT_BRANCH" ]] || continue
          rm_model="$(extract_model "${BASH_REMATCH[1]}")"
          [[ -n "$rm_model" ]] && A_MODEL="$rm_model"
        fi
      done < "$TARGET_QA_FILE"
    fi
    LEASE_FILE="$REPO_DIR/status/coordinator.lease"
    if [[ -z "$A_MODEL" && -f "$LEASE_FILE" ]]; then
      lk=""; lv=""
      while IFS='=' read -r lk lv; do
        [[ "$lk" == "model" ]] && A_MODEL="${lv%$'\r'}"
      done < "$LEASE_FILE"
    fi

    if [[ -z "$QA_MODEL" || -z "$A_MODEL" ]]; then
      echo "[WARN] Cross-model QA: model info incomplete (QA='${QA_MODEL:-?}', author='${A_MODEL:-?}'); single-model fallback, not blocking." >&2
    else
      QF="$(model_family "$QA_MODEL")"; AF="$(model_family "$A_MODEL")"
      if [[ "$QF" == "$AF" ]]; then
        echo "[FAIL] Cross-model QA required: author and QA used the same model family ('${QF}'). Re-review with a different model." >&2
        ERRORS=$((ERRORS + 1))
      else
        qlog "[PASS] Cross-model QA: author '${A_MODEL}' (${AF}) reviewed by '${QA_MODEL}' (${QF})."
      fi
    fi
  fi
fi

# -----------------------------------------------------------------------------
# Gate 7: HANDOFF.md mechanical caps (--check-handoff, or auto when HANDOFF.md
# is in the branch diff). Saves Frontier QA tokens on deterministic cap checks:
#   FAIL if HANDOFF.md > 160 lines, or any non-table line / table cell > 200 chars.
#   WARN if HANDOFF.md > 150 lines.
# -----------------------------------------------------------------------------
HANDOFF_IN_DIFF=false
HANDOFF_SUMMARY="skipped"
if [[ -n "$CHANGED_FILES" ]] && printf '%s\n' "$CHANGED_FILES" | grep -qx 'HANDOFF.md'; then
  HANDOFF_IN_DIFF=true
fi
if [[ "$CHECK_HANDOFF" == true || "$HANDOFF_IN_DIFF" == true ]]; then
  HANDOFF_PATH="$REPO_DIR/HANDOFF.md"
  qlog "-----------------------------------------------------------------"
  qlog "[HANDOFF] Checking HANDOFF.md mechanical caps..."
  if [[ ! -f "$HANDOFF_PATH" ]]; then
    if [[ "$CHECK_HANDOFF" == true ]]; then
      qlog "[WARN] --check-handoff given but no HANDOFF.md at ${HANDOFF_PATH}."
      HANDOFF_SUMMARY="missing"
    fi
  else
    HO_LINES="$(wc -l < "$HANDOFF_PATH" | tr -d ' ')"
    if [[ -s "$HANDOFF_PATH" && -n "$(tail -c 1 "$HANDOFF_PATH")" ]]; then HO_LINES=$((HO_LINES + 1)); fi
    HO_OVER=0
    ho_lineno=0
    while IFS= read -r hline || [[ -n "$hline" ]]; do
      ho_lineno=$((ho_lineno + 1))
      if [[ "$hline" =~ ^[[:space:]]*\| ]]; then
        # Pipe-delimited table row: check each cell.
        rest="$hline"
        cellno=0
        while [[ -n "$rest" ]]; do
          cell="${rest%%|*}"
          if [[ "$rest" == *"|"* ]]; then rest="${rest#*|}"; else rest=""; fi
          cellno=$((cellno + 1))
          if (( ${#cell} > 200 )); then
            echo "[FAIL] HANDOFF.md:${ho_lineno} table cell ${cellno} exceeds 200 chars (${#cell})." >&2
            HO_OVER=$((HO_OVER + 1))
          fi
        done
      else
        if (( ${#hline} > 200 )); then
          echo "[FAIL] HANDOFF.md:${ho_lineno} line exceeds 200 chars (${#hline})." >&2
          HO_OVER=$((HO_OVER + 1))
        fi
      fi
    done < "$HANDOFF_PATH"
    if (( HO_LINES > 160 )); then
      echo "[FAIL] HANDOFF.md is ${HO_LINES} lines (> 160 cap)." >&2
      ERRORS=$((ERRORS + 1))
      HANDOFF_SUMMARY="fail"
    elif (( HO_LINES > 150 )); then
      qlog "[WARN] HANDOFF.md is ${HO_LINES} lines (> 150; approaching the 160 cap)."
      HANDOFF_SUMMARY="warn(${HO_LINES}L)"
    fi
    if (( HO_OVER > 0 )); then
      echo "[FAIL] HANDOFF.md has ${HO_OVER} over-length line(s)/cell(s) (> 200 chars)." >&2
      ERRORS=$((ERRORS + 1))
      HANDOFF_SUMMARY="fail"
    fi
    if (( HO_LINES <= 150 && HO_OVER == 0 )); then
      qpass "HANDOFF.md within caps (${HO_LINES} lines, no over-length lines/cells)."
      HANDOFF_SUMMARY="ok(${HO_LINES}L)"
    fi
  fi
fi

# -----------------------------------------------------------------------------
# Summary and Final Verdict
# -----------------------------------------------------------------------------
HEAD_SHORT="${HEAD_SHA:0:12}"
if [[ "$ERRORS" -eq 0 ]]; then
  if [[ "$PRE_QA" == true ]]; then
    if [[ "$QUIET" == true ]]; then
      printf '[PRE-QA PASS] %s@%s | files:%s | secrets:clean | qa:pre-qa (NOT a merge gate) | handoff:%s\n' \
        "$CURRENT_BRANCH" "$HEAD_SHORT" "$FILE_COUNT" "$HANDOFF_SUMMARY"
    else
      echo "================================================================="
      echo "[PRE-QA PASS] Branch '${CURRENT_BRANCH}'@${HEAD_SHORT} passed local hygiene checks (NOT a merge gate: QA APPROVE ${CURRENT_BRANCH}@${HEAD_SHORT} still required)."
      echo "================================================================="
    fi
    exit 3
  fi
  if [[ "$QUIET" == true ]]; then
    printf '[PASS] %s@%s | files:%s | secrets:clean | qa:%s | handoff:%s\n' \
      "$CURRENT_BRANCH" "$HEAD_SHORT" "$FILE_COUNT" "$QA_SUMMARY" "$HANDOFF_SUMMARY"
  else
    echo "================================================================="
    echo "[ALL CHECKS PASSED] Branch '${CURRENT_BRANCH}' is verified and ready for merge."
    echo "================================================================="
  fi
  exit 0
else
  if [[ "$QUIET" == true ]]; then
    echo "[VERIFICATION FAILED] ${ERRORS} check(s) failed. Fix issues before merge." >&2
  else
    echo "================================================================="
    echo "[VERIFICATION FAILED] ${ERRORS} check(s) failed. Fix issues before merge." >&2
    echo "================================================================="
  fi
  exit 1
fi
