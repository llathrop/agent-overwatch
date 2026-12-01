#!/usr/bin/env bash
set -euo pipefail

# -----------------------------------------------------------------------------
# Agent Overwatch — SKILL.md Reference Coverage Checker
# Usage: check_skill_refs.sh [--skill-dir DIR] [-h|--help]
# -----------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

show_help() {
  cat <<'EOF'
Agent Overwatch — SKILL.md Reference Coverage Checker

Verifies that SKILL.md maintains a "Required References" table covering every
file in references/*.md, that every listed reference exists on disk, and that
SKILL.md includes an explicit "MANDATORY:" point-of-use pointer for each one.

Usage:
  check_skill_refs.sh [--skill-dir DIR] [-h|--help]

Options:
  --skill-dir DIR   Path to the skill directory containing SKILL.md and
                    references/ (default: parent directory of scripts/)
  -h, --help        Show this help message and exit

Exit codes:
  0  All reference checks passed
  1  Missing/incomplete Required References table, missing file, or missing
     MANDATORY: point-of-use pointer
EOF
}

need_arg() {
  local opt="$1"
  shift
  if [[ $# -lt 1 || -z "$1" || "$1" == -* ]]; then
    echo "[ERROR] Option ${opt} requires a directory value." >&2
    exit 1
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skill-dir)
      need_arg "$1" "${2-}"
      SKILL_DIR="$2"
      shift 2
      ;;
    -h|--help)
      show_help
      exit 0
      ;;
    *)
      echo "[ERROR] Unknown argument: $1" >&2
      echo "Run '$0 --help' for usage." >&2
      exit 1
      ;;
  esac
done

SKILL_MD="${SKILL_DIR}/SKILL.md"
REFS_DIR="${SKILL_DIR}/references"
FAILS=0

fail() {
  echo "[FAIL] $1" >&2
  FAILS=$((FAILS + 1))
}

if [[ ! -f "$SKILL_MD" ]]; then
  echo "[FAIL] SKILL.md not found at: ${SKILL_MD}" >&2
  exit 1
fi

if [[ ! -d "$REFS_DIR" ]]; then
  echo "[FAIL] references/ directory not found at: ${REFS_DIR}" >&2
  exit 1
fi

# Collect references/*.md files on disk (Bash 3.2 safe, sorted)
DISK_REFS=()
while IFS= read -r ref_path; do
  [[ -n "$ref_path" ]] || continue
  DISK_REFS+=("$(basename "$ref_path")")
done < <(find "$REFS_DIR" -maxdepth 1 -type f -name '*.md' | sort)

if [[ ${#DISK_REFS[@]} -eq 0 ]]; then
  echo "[FAIL] No *.md files found in ${REFS_DIR}" >&2
  exit 1
fi

# Extract lines inside the "Required References" table and record line numbers
TABLE_LINES_INFO="$(awk '
  BEGIN { in_sec = 0; in_tbl = 0 }
  /^#{1,6}[[:space:]]+.*Required References/ { in_sec = 1; next }
  in_sec && /^#{1,6}[[:space:]]+/ { exit }
  in_sec && /^[[:space:]]*\|/ {
    in_tbl = 1
    print NR ":" $0
    next
  }
  in_sec && in_tbl && !/^[[:space:]]*\|/ { exit }
' "$SKILL_MD")"

if [[ -z "$TABLE_LINES_INFO" ]]; then
  fail "SKILL.md is missing a 'Required References' section with a Markdown table."
fi

TABLE_REFS=()
TABLE_LINE_NUMS=()

if [[ -n "$TABLE_LINES_INFO" ]]; then
  row_idx=0
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    lnum="${entry%%:*}"
    line="${entry#*:}"
    TABLE_LINE_NUMS+=("$lnum")
    row_idx=$((row_idx + 1))

    # Skip header row (row 1) and separator row (| --- | ...)
    if [[ "$row_idx" -eq 1 ]]; then
      continue
    fi
    if printf '%s\n' "$line" | grep -qE '^[[:space:]]*\|[[:space:]:-]+\|'; then
      continue
    fi

    # Extract column 1 (between first and second '|')
    col1="$(printf '%s\n' "$line" | awk -F'|' '{print $2}')"
    # Extract *.md filename from references/<file>.md or [text](./references/<file>.md) or `<file>.md`
    ref_match="$(printf '%s\n' "$col1" | grep -oE '[A-Za-z0-9._-]+\.md' | tail -n 1 || true)"
    if [[ -n "$ref_match" ]]; then
      TABLE_REFS+=("$ref_match")
    else
      fail "Required References table row at line ${lnum} has no valid .md reference in column 1: ${col1}"
    fi
  done <<< "$TABLE_LINES_INFO"
fi

if [[ ${#TABLE_REFS[@]} -eq 0 ]]; then
  fail "Required References table in SKILL.md contains zero reference entries."
fi

# Helper for membership check (Bash 3.2 safe)
in_list() {
  local needle="$1"
  shift
  local item
  for item in "$@"; do
    if [[ "$item" == "$needle" ]]; then
      return 0
    fi
  done
  return 1
}

# 1. Verify every references/*.md on disk is listed in the table
for disk_ref in "${DISK_REFS[@]}"; do
  if [[ ${#TABLE_REFS[@]} -eq 0 ]] || ! in_list "$disk_ref" "${TABLE_REFS[@]}"; then
    fail "Disk file references/${disk_ref} is NOT listed in SKILL.md Required References table."
  fi
done

# 2. Verify every listed reference exists on disk
if [[ ${#TABLE_REFS[@]} -gt 0 ]]; then
  for tbl_ref in "${TABLE_REFS[@]}"; do
    if [[ ! -f "${REFS_DIR}/${tbl_ref}" ]]; then
      fail "Required References table lists references/${tbl_ref}, but file does not exist on disk."
    fi
  done
fi

# 3. Verify explicit MANDATORY: point-of-use pointer exists outside the table for each listed ref
if [[ ${#TABLE_REFS[@]} -gt 0 ]]; then
  for tbl_ref in "${TABLE_REFS[@]}"; do
    found_pointer=0
    while IFS= read -r match_entry; do
      [[ -n "$match_entry" ]] || continue
      m_lnum="${match_entry%%:*}"
      if [[ ${#TABLE_LINE_NUMS[@]} -eq 0 ]] || ! in_list "$m_lnum" "${TABLE_LINE_NUMS[@]}"; then
        found_pointer=1
        break
      fi
    done < <(grep -nE "MANDATORY:.*references/${tbl_ref}" "$SKILL_MD" || true)

    if [[ "$found_pointer" -eq 0 ]]; then
      fail "SKILL.md lacks an explicit 'MANDATORY: ... references/${tbl_ref}' point-of-use pointer outside the Required References table."
    fi
  done
fi

if [[ "$FAILS" -gt 0 ]]; then
  echo "[FAIL] Reference check failed with ${FAILS} error(s) in ${SKILL_MD}." >&2
  exit 1
fi

echo "[PASS] SKILL.md Required References verified: ${#TABLE_REFS[@]} table entries, ${#DISK_REFS[@]} disk files, all MANDATORY pointers present."
exit 0
