#!/usr/bin/env bash
set -euo pipefail

# -----------------------------------------------------------------------------
# Agent Overwatch — Atomic, timestamped AGENT_BUS.md appender
# Usage: bus_append.sh --from ROLE --to LIST --type TYPE --subject TEXT
#                      [--ref auto|BRANCH@SHA] [--bus PATH] [--repo DIR] < body
#        bus_append.sh --rotate [--keep-entries N] [--bus PATH] [--archive-dir DIR]
#                      [--repo DIR]
# -----------------------------------------------------------------------------

FROM=""
TO=""
TYPE=""
SUBJECT=""
REF=""
BUS=""
REPO_DIR="."
MODEL="${AO_MODEL:-}"
ROTATE=false
KEEP_ENTRIES="40"
KEEP_ENTRIES_SET=false
ARCHIVE_DIR=""

VALID_TYPES=("TAKEOVER" "BRIEF" "ACTION" "RESULT" "CONCERN" "QA APPROVE" "QA HOLD" "STATUS" "USAGE")

show_help() {
  cat <<'EOF'
Agent Overwatch — append one entry to the coordination bus (AGENT_BUS.md)

Usage:
  bus_append.sh --from ROLE --to LIST --type TYPE --subject TEXT \
                [--ref auto|BRANCH@SHA] [--bus PATH] [--repo DIR] < body.txt
  bus_append.sh --rotate [--keep-entries N] [--bus PATH] [--archive-dir DIR] \
                [--repo DIR]

Writes, atomically (flock when available, else an O_EXCL <bus>.lock file whose
holder is recovered if its pid is dead or it is older than 60s):

  ### [YYYY-MM-DD HH:MM:SS UTC] <from> -> <to> | <TYPE> [<branch>@<sha>] <subject>
  <body read from stdin; may be empty>

Options:
  --from ROLE       Author role/id (QA verdicts require a role containing "qa")
  --to LIST         Recipient(s), e.g. "qa-1,coordinator" or "all"
  --type TYPE       One of: TAKEOVER BRIEF ACTION RESULT CONCERN "QA APPROVE"
                    "QA HOLD" STATUS USAGE
  --subject TEXT    One-line subject
  --model MODEL     Optional author model (or $AO_MODEL). When non-empty, adds
                    "[model=MODEL]" after <from> in the header. Validated against
                    ^[A-Za-z0-9._:/-]{1,64}$.
  --ref REF         "auto" = current branch@12-char HEAD sha of --repo, or an
                    explicit BRANCH@SHA (sha >= 7 hex chars). Required for QA
                    APPROVE / QA HOLD.
  --bus PATH        Bus file (default: <repo toplevel>/AGENT_BUS.md). Must exist.
  --repo DIR        Git repo used for --ref auto and the default bus (default: .)
  --rotate          Archive entries older than the last N (--keep-entries) into
                    <archive-dir>/AGENT_BUS-YYYYMMDD-HHMMSS.md (0600 perms) and
                    rewrite the active bus in place with preamble, archive
                    pointer comment, and kept entries. Uses the same lock as
                    append; saves a 0600 .pre-rotate.bak copy before rewrite.
                    Rotate only when no lane awaits merge and agents are
                    quiescent — lockless/heredoc fallback appends MUST NOT run
                    during --rotate (pre-write size/cksum check is best-effort).
  --keep-entries N  Number of most recent entries to keep on --rotate (default: 40)
  --archive-dir DIR Archive directory for --rotate (default: <bus_dir>/status/archive,
                    created with 0700 perms)
  -h, --help        Show this help

The UTC timestamp is stamped automatically. The entry is refused (exit 2) if the
subject or body matches a secret pattern (only the line number is reported), or
if a body line starts with a Markdown heading marker ("# ", "## ", "###...")
that could forge an entry header such as a QA verdict.

Environment: BUS_APPEND_LOCK_WAIT (default 30s), BUS_APPEND_LOCK_STALE (60s),
BUS_APPEND_NO_FLOCK=1 (force the lockfile fallback),
AO_BUS_ROTATE_FAIL_WRITE=1 (test-only: simulate partial/failed --rotate write).

Exit codes: 0 written, 1 usage / IO / lock timeout, 2 refused (secret or
forged-header pattern detected).
EOF
}

die() {
  echo "[ERROR] $*" >&2
  exit 1
}

need_arg() {
  local opt="$1"
  shift
  if [[ $# -lt 1 || -z "$1" || "$1" == --* ]]; then
    die "Option ${opt} requires a value. Run '$0 --help' for usage."
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) show_help; exit 0 ;;
    --from)    need_arg "$@"; FROM="$2"; shift 2 ;;
    --to)      need_arg "$@"; TO="$2"; shift 2 ;;
    --type)    need_arg "$@"; TYPE="$2"; shift 2 ;;
    --subject) need_arg "$@"; SUBJECT="$2"; shift 2 ;;
    --ref)     need_arg "$@"; REF="$2"; shift 2 ;;
    --bus)          need_arg "$@"; BUS="$2"; shift 2 ;;
    --repo)         need_arg "$@"; REPO_DIR="$2"; shift 2 ;;
    --model)        need_arg "$@"; MODEL="$2"; shift 2 ;;
    --rotate)       ROTATE=true; shift ;;
    --keep-entries) need_arg "$@"; KEEP_ENTRIES="$2"; KEEP_ENTRIES_SET=true; shift 2 ;;
    --archive-dir)  need_arg "$@"; ARCHIVE_DIR="$2"; shift 2 ;;
    *) die "Unknown argument: $1. Run '$0 --help' for usage." ;;
  esac
done

if [[ "$ROTATE" == true ]]; then
  if [[ -n "$FROM" || -n "$TO" || -n "$TYPE" || -n "$SUBJECT" || -n "$REF" ]]; then
    die "--rotate cannot be combined with append options (--from, --to, --type, --subject, --ref)"
  fi
  [[ "$KEEP_ENTRIES" =~ ^[0-9]+$ ]] || die "--keep-entries must be a non-negative integer (got: $KEEP_ENTRIES)"
else
  if [[ "$KEEP_ENTRIES_SET" == true || -n "$ARCHIVE_DIR" ]]; then
    die "--keep-entries and --archive-dir require --rotate"
  fi
  [[ -n "$FROM" ]] || die "--from is required"
  [[ -n "$TO" ]] || die "--to is required"
  [[ -n "$TYPE" ]] || die "--type is required"
  [[ -n "$SUBJECT" ]] || die "--subject is required"

  for pair in "from:$FROM" "to:$TO" "type:$TYPE" "subject:$SUBJECT" "ref:$REF"; do
    if [[ "$pair" == *$'\n'* || "$pair" == *$'\r'* ]]; then
      die "--${pair%%:*} must be a single line"
    fi
  done
  [[ "$FROM" != *"->"* && "$FROM" != *"|"* ]] || die "--from must not contain '->' or '|'"
  [[ "$TO" != *"|"* ]] || die "--to must not contain '|'"
  if [[ -n "$MODEL" ]]; then
    [[ "$MODEL" =~ ^[A-Za-z0-9._:/-]{1,64}$ ]] || die "--model must match ^[A-Za-z0-9._:/-]{1,64}$"
  fi

  type_ok=false
  for t in "${VALID_TYPES[@]}"; do
    [[ "$TYPE" == "$t" ]] && type_ok=true
  done
  if [[ "$type_ok" != true ]]; then
    die "Invalid --type '$TYPE'. Valid: TAKEOVER, BRIEF, ACTION, RESULT, CONCERN, QA APPROVE, QA HOLD, STATUS, USAGE"
  fi

  if [[ "$TYPE" == QA\ * ]]; then
    from_lc="$(printf '%s' "$FROM" | tr '[:upper:]' '[:lower:]')"  # bash 3.2-safe lowercase
    [[ "$from_lc" == *qa* ]] || die "'$TYPE' must be written by a QA role (--from must contain 'qa'); QA writes its own verdicts."
    [[ -n "$REF" ]] || die "'$TYPE' requires --ref auto|BRANCH@SHA"
  fi

  # Resolve --ref
  if [[ "$REF" == "auto" ]]; then
    [[ -d "$REPO_DIR" ]] || die "--repo directory does not exist: $REPO_DIR"
    branch="$(git -C "$REPO_DIR" symbolic-ref --short HEAD 2>/dev/null || true)"
    [[ -n "$branch" ]] || die "--ref auto: $REPO_DIR is not a git repo or HEAD is detached"
    sha="$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || true)"
    [[ -n "$sha" ]] || die "--ref auto: cannot resolve HEAD in $REPO_DIR"
    REF="${branch}@${sha:0:12}"
  elif [[ -n "$REF" ]]; then
    [[ "$REF" =~ ^[^[:space:]]+@[0-9a-fA-F]{7,40}$ ]] || die "--ref must be 'auto' or BRANCH@SHA (sha >= 7 hex chars): $REF"
  fi
fi

# Resolve bus path
if [[ -z "$BUS" ]]; then
  top="$(git -C "$REPO_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
  BUS="${top:-$REPO_DIR}/AGENT_BUS.md"
fi
[[ -f "$BUS" ]] || die "Bus file does not exist: $BUS"
[[ -w "$BUS" ]] || die "Bus file is not writable: $BUS"
if [[ "$ROTATE" == true && -L "$BUS" ]]; then
  die "Refusing to rotate symlinked bus file: $BUS"
fi

# Body from stdin (a terminal on stdin means "no body")
BODY=""
if [[ "$ROTATE" != true && ! -t 0 ]]; then
  BODY="$(cat)"
fi

# -----------------------------------------------------------------------------
# Secret refusal (same pattern library as verify_atomic_branch.sh).
# Only line numbers are reported, never content.
# -----------------------------------------------------------------------------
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
PW_REGEX='(PASSWORD|PASSWD|SECRET_KEY|API_SECRET)[[:space:]]*[:=][[:space:]]*["'\''][^"'\'' ]{8,}["'\'']'
PW_PLACEHOLDER='(\{\{|\}\}|<.*>|TODO|CHANGEME|example|placeholder|dummy|sample|your_|default|none|null|false|true)'

TMP="$(mktemp -d)"
LOCK_FILE=""
LOCK_TOKEN=""
# Remove the lockfile only if it still holds our token (never someone else's)
release_lock() {
  if [[ -n "$LOCK_FILE" && "$(cat -- "$LOCK_FILE" 2>/dev/null || true)" == "$LOCK_TOKEN" ]]; then
    rm -f -- "$LOCK_FILE"
  fi
  LOCK_FILE=""
}
BREAK_FILE=""
ROTATE_TMP=""
cleanup() {
  rm -rf "$TMP"
  if [[ -n "$ROTATE_TMP" ]]; then rm -f -- "$ROTATE_TMP"; fi
  release_lock
  if [[ -n "$BREAK_FILE" ]]; then rm -f -- "$BREAK_FILE"; fi
}
trap cleanup EXIT

if [[ "$ROTATE" != true ]]; then
  # Line 1 = subject, line N+1 = body line N
  { printf '%s\n' "$SUBJECT"; [[ -n "$BODY" ]] && printf '%s\n' "$BODY"; } > "$TMP/check.txt"
  hits="$(
    {
      for re in "${SECRET_REGEXES[@]}"; do
        grep -n -E -e "$re" -- "$TMP/check.txt" 2>/dev/null | cut -d: -f1 || true
      done
      grep -n -E -e "$PW_REGEX" -- "$TMP/check.txt" 2>/dev/null | grep -viE -e "$PW_PLACEHOLDER" | cut -d: -f1 || true
    } | sort -n -u
  )"
  if [[ -n "$hits" ]]; then
    while IFS= read -r n; do
      [[ -n "$n" ]] || continue
      if [[ "$n" -eq 1 ]]; then
        echo "[REFUSED] Secret pattern detected in subject" >&2
      else
        echo "[REFUSED] Secret pattern detected in body line $((n - 1))" >&2
      fi
    done <<< "$hits"
    echo "[REFUSED] Nothing was written to $BUS. Reference variable names or file paths instead of values." >&2
    exit 2
  fi

  # ---------------------------------------------------------------------------
  # Header-injection refusal: a body line that could be parsed as a new bus entry
  # header or a section break and so forge an entry (e.g. a STATUS pasting a
  # "| QA APPROVE <branch>@<sha>" line). Refused shapes at column 0:
  #   - Markdown heading markers: ^#{1,6} + space, or anything starting "###"
  #   - a "[ROLE-ID]" prefix matching the post-"### [ts]" header shape
  #   - a lone Markdown separator line: --- / *** / === (3+)
  # ---------------------------------------------------------------------------
  if [[ -n "$BODY" ]]; then
    hdr_hits="$(printf '%s\n' "$BODY" \
      | grep -n -E -e '^(#{1,6}([[:space:]]|$)|###|\[[A-Za-z0-9._-]+\]|(---+|\*\*\*+|===+)[[:space:]]*$)' \
      | cut -d: -f1 || true)"
    if [[ -n "$hdr_hits" ]]; then
      while IFS= read -r n; do
        [[ -n "$n" ]] && echo "[REFUSED] Body line ${n} could forge a bus entry header or section break; refused." >&2
      done <<< "$hdr_hits"
      echo "[REFUSED] Nothing was written to $BUS. Indent the line, quote it in backticks, or drop the leading marker." >&2
      exit 2
    fi
  fi
fi

# -----------------------------------------------------------------------------
# Atomic append (timestamp taken inside the lock so entries are ordered)
# -----------------------------------------------------------------------------
# Portable truncate of $BUS back to a byte size (rollback after a failed write).
truncate_bus() { # $1 = prior byte size
  local size="$1"
  if command -v truncate >/dev/null 2>&1; then
    truncate -s "$size" "$BUS" 2>/dev/null && return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os,sys; os.truncate(sys.argv[1], int(sys.argv[2]))' "$BUS" "$size" 2>/dev/null && return 0
  fi
  # Last resort: rewrite the first $size bytes.
  dd if="$BUS" of="$BUS.rollback.$$" bs=1 count="$size" 2>/dev/null \
    && mv -f "$BUS.rollback.$$" "$BUS" 2>/dev/null && return 0
  rm -f "$BUS.rollback.$$" 2>/dev/null
  return 1
}

write_entry() {
  local ts header lead="" prior_size
  ts="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
  header="### [${ts}] ${FROM}"
  [[ -n "$MODEL" ]] && header+=" [model=${MODEL}]"
  header+=" -> ${TO} | ${TYPE}"
  [[ -n "$REF" ]] && header+=" ${REF}"
  header+=" ${SUBJECT}"
  # Keep entries separated even if the file lacks a trailing newline
  if [[ -s "$BUS" && -n "$(tail -c 1 "$BUS")" ]]; then
    lead=$'\n'
  fi
  local entry="${lead}"$'\n'"${header}"$'\n'
  [[ -n "$BODY" ]] && entry+="${BODY}"$'\n'
  # Capture the current byte size inside the lock; on a failed append, roll the
  # file back to exactly this size so a partial entry never lingers.
  prior_size="$(wc -c < "$BUS" 2>/dev/null | tr -d ' ')"
  [[ "$prior_size" =~ ^[0-9]+$ ]] || prior_size=""
  if ! printf '%s' "$entry" >&9; then
    if [[ -n "$prior_size" ]]; then
      truncate_bus "$prior_size" || echo "[ERROR] append failed and rollback to ${prior_size} bytes failed for $BUS" >&2
    fi
    die "failed to append entry to $BUS"
  fi
  HEADER_WRITTEN="$header"
}

rotate_bus() {
  local total archive_count pre_file arch_file keep_file
  local bus_dir bus_base target_archive_dir ts_file arch_base arch_path suffix
  local bak_path bak_suffix tmp_bus ts_utc ptr_line
  local pre_size pre_cksum cur_size cur_cksum expected_bytes actual_bytes write_rc

  if [[ -L "$BUS" ]]; then
    die "Refusing to rotate symlinked bus file: $BUS"
  fi

  pre_size="$(wc -c < "$BUS" | tr -d ' ')"
  pre_cksum="$(cksum < "$BUS")"

  total="$(grep -c '^### \[' "$BUS" || true)"
  [[ "$total" =~ ^[0-9]+$ ]] || total=0
  if (( total <= KEEP_ENTRIES )); then
    ROTATE_MSG="[OK] rotate: ${BUS} has ${total} entries (<= ${KEEP_ENTRIES}); nothing to archive."
    return 0
  fi

  archive_count=$((total - KEEP_ENTRIES))
  pre_file="$TMP/preamble.txt"
  arch_file="$TMP/archive.txt"
  keep_file="$TMP/keep.txt"
  : > "$pre_file"
  : > "$arch_file"
  : > "$keep_file"

  awk -v archive_count="$archive_count" \
      -v pre_file="$pre_file" \
      -v arch_file="$arch_file" \
      -v keep_file="$keep_file" '
    BEGIN { entry = 0 }
    /^### \[/ { entry++ }
    {
      if (entry == 0) {
        print > pre_file
      } else if (entry <= archive_count) {
        print > arch_file
      } else {
        print > keep_file
      }
    }
  ' "$BUS"

  bus_dir="$(cd "$(dirname "$BUS")" && pwd)"
  bus_base="$(basename "$BUS")"
  target_archive_dir="${ARCHIVE_DIR:-${bus_dir}/status/archive}"
  mkdir -p "$target_archive_dir" || die "Failed to create archive directory: $target_archive_dir"
  chmod 0700 "$target_archive_dir" || die "Failed to set 0700 permissions on archive directory: $target_archive_dir"

  ts_file="$(date -u '+%Y%m%d-%H%M%S')"
  arch_base="${target_archive_dir}/AGENT_BUS-${ts_file}"
  arch_path="${arch_base}.md"
  suffix=0
  while ! ( umask 077; set -o noclobber; : > "$arch_path" ) 2>/dev/null; do
    suffix=$((suffix + 1))
    arch_path="${arch_base}-${suffix}.md"
  done
  chmod 0600 "$arch_path" || { rm -f -- "$arch_path"; die "Failed to set 0600 permissions on archive file: $arch_path"; }

  if ! { cat "$pre_file" "$arch_file" > "$arch_path"; }; then
    rm -f -- "$arch_path"
    die "Failed to write archive file: $arch_path"
  fi

  tmp_bus="$(mktemp "${TMP}/${bus_base}.rotate.XXXXXX")"
  ROTATE_TMP="$tmp_bus"

  ts_utc="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
  ptr_line="<!-- Archived ${archive_count} entries to ${arch_path} at ${ts_utc} -->"
  {
    cat "$pre_file"
    if [[ -s "$pre_file" && -n "$(tail -c 1 "$pre_file")" ]]; then
      printf '\n'
    fi
    printf '%s\n' "$ptr_line"
    if [[ -s "$keep_file" ]]; then
      printf '\n'
      cat "$keep_file"
    fi
  } > "$tmp_bus" || die "Failed to write rotated bus temp file: $tmp_bus"

  # Create a durable 0600 pre-rotation backup outside $TMP before touching $BUS.
  # Never deleted by the EXIT trap; removed only after exact byte-count match.
  bak_path="${arch_base}.pre-rotate.bak"
  bak_suffix=0
  while ! ( umask 077; set -o noclobber; : > "$bak_path" ) 2>/dev/null; do
    bak_suffix=$((bak_suffix + 1))
    bak_path="${arch_base}-${bak_suffix}.pre-rotate.bak"
  done
  chmod 0600 "$bak_path" || { rm -f -- "$bak_path"; die "Failed to set 0600 permissions on backup file: $bak_path"; }
  if ! cat -- "$BUS" > "$bak_path"; then
    rm -f -- "$bak_path"
    die "Failed to write pre-rotation backup: $bak_path"
  fi

  cur_size="$(wc -c < "$BUS" | tr -d ' ')"
  cur_cksum="$(cksum < "$BUS")"
  if [[ "$cur_size" != "$pre_size" || "$cur_cksum" != "$pre_cksum" ]]; then
    rm -f -- "$arch_path" "$bak_path"
    die "Bus file $BUS changed during rotation (concurrent lockless write); aborting without modifying $BUS"
  fi

  # Rewrite in place so the inode and existing permissions are preserved
  # across Linux/macOS and waiting O_APPEND flock holders keep the same inode.
  expected_bytes="$(wc -c < "$tmp_bus" | tr -d ' ')"
  write_rc=0
  if [[ "${AO_BUS_ROTATE_FAIL_WRITE:-0}" == "1" ]]; then  # test-only
    head -c 16 "$tmp_bus" > "$BUS" 2>/dev/null || : > "$BUS"
    write_rc=1
  else
    cat "$tmp_bus" > "$BUS" || write_rc=$?
  fi

  actual_bytes="$(wc -c < "$BUS" 2>/dev/null | tr -d ' ')"
  [[ "$actual_bytes" =~ ^[0-9]+$ ]] || actual_bytes=0
  if [[ "$write_rc" -ne 0 ]] || (( actual_bytes < expected_bytes )); then
    echo "[ERROR] Failed to rewrite bus file cleanly ($BUS: wrote ${actual_bytes}/${expected_bytes} bytes). Recovery backup preserved at: ${bak_path}" >&2
    exit 1
  fi
  if (( actual_bytes > expected_bytes )); then
    echo "[WARN] Bus file $BUS grew during rotation (${actual_bytes} > ${expected_bytes} bytes; concurrent writer detected). Pre-rotation backup preserved at: ${bak_path}" >&2
  else
    rm -f -- "$bak_path"
  fi
  rm -f -- "$tmp_bus"
  ROTATE_TMP=""
  ROTATE_MSG="[OK] rotate: archived ${archive_count} entries to ${arch_path}; kept ${KEEP_ENTRIES} entries in ${BUS}"
}

HEADER_WRITTEN=""
ROTATE_MSG=""
# BUS_APPEND_NO_FLOCK=1 forces the lockfile fallback (used by tests)
if [[ "${BUS_APPEND_NO_FLOCK:-0}" != 1 ]] && command -v flock >/dev/null 2>&1; then
  # Bounded non-blocking poll: BusyBox flock (Alpine) has no -w timeout option,
  # but both util-linux and BusyBox support -n.
  flock_wait="${BUS_APPEND_LOCK_WAIT:-30}"
  [[ "$flock_wait" =~ ^[0-9]+$ ]] || die "BUS_APPEND_LOCK_WAIT must be an integer"
  flock_tries=0
  while :; do
    exec 9>>"$BUS"
    if flock -n -x 9 2>/dev/null; then
      # If a concurrent --rotate replaced $BUS while we waited on the old inode,
      # close FD 9 and reopen the new $BUS inode.
      if [[ -e /dev/fd/9 && ! /dev/fd/9 -ef "$BUS" ]]; then
        exec 9>&-
        continue
      fi
      break
    fi
    exec 9>&-
    flock_tries=$((flock_tries + 1))
    [[ "$flock_tries" -le $((flock_wait * 10)) ]] || die "Timed out after ${flock_wait}s waiting for lock on $BUS"
    sleep 0.1
  done
  if [[ "$ROTATE" == true ]]; then
    rotate_bus
  else
    write_entry
  fi
  exec 9>&-
else
  # Fallback: O_EXCL lockfile created by bash noclobber (open(2) O_CREAT|O_EXCL),
  # holding "<pid> <epoch> <nonce>". This deliberately avoids the external
  # mkdir(1) binary: mkdir(2) is atomic, but the uutils coreutils 0.10.0 mkdir
  # binary (installed as the system coreutils on some hosts) was observed to let
  # several racing callers "succeed", admitting multiple lock holders. Do not
  # revert to `mkdir "$lock"` without re-running the concurrency tests.
  #
  # A lock whose pid is dead, or that is older than BUS_APPEND_LOCK_STALE
  # seconds (default 60), or that stays empty/malformed for ~2s, is broken by
  # an atomic rename (mv -> rename(2)) and re-checked before deletion.
  # Known limit: breaking a live holder that is merely older than the stale
  # threshold can race with its own release in a microsecond window.
  lock="${BUS}.lock"
  stale_secs="${BUS_APPEND_LOCK_STALE:-60}"
  wait_secs="${BUS_APPEND_LOCK_WAIT:-30}"
  [[ "$stale_secs" =~ ^[0-9]+$ && "$wait_secs" =~ ^[0-9]+$ ]] || die "BUS_APPEND_LOCK_STALE / BUS_APPEND_LOCK_WAIT must be integers"
  max_tries=$((wait_secs * 10))

  pid_alive() {
    kill -0 "$1" 2>/dev/null && return 0
    # kill -0 also fails with EPERM for another user's live process
    command -v ps >/dev/null 2>&1 && ps -p "$1" >/dev/null 2>&1 && return 0
    return 1
  }
  # Breakers are serialized by "<lock>.break" (also O_EXCL) and re-read the lock
  # immediately before renaming it, so a waiter acting on an old view cannot
  # steal a lock that a live process has just acquired.
  break_stale_lock() { # $1 = content we judged stale
    local brk="${lock}.break" moved="${lock}.stale.$$" bpid
    if ! ( set -o noclobber; printf '%s\n' "$$" > "$brk" ) 2>/dev/null; then
      # Another breaker is active; clear it only if that breaker died
      bpid="$(cat -- "$brk" 2>/dev/null || true)"
      if [[ "$bpid" =~ ^[0-9]+$ ]] && ! pid_alive "$bpid"; then rm -f -- "$brk"; fi
      return 0
    fi
    BREAK_FILE="$brk"
    if [[ "$(cat -- "$lock" 2>/dev/null || true)" == "$1" ]] && mv -f -- "$lock" "$moved" 2>/dev/null; then
      if [[ "$(cat -- "$moved" 2>/dev/null || true)" == "$1" ]]; then
        echo "[WARN] Broke stale lock $lock (holder: ${1:-<empty>})" >&2
      else
        # Lost a microsecond race: put the fresh lock back if the slot is free
        ( set -o noclobber; cat -- "$moved" > "$lock" ) 2>/dev/null || true
      fi
      rm -f -- "$moved"
    fi
    rm -f -- "$brk"
    BREAK_FILE=""
  }

  tries=0
  same_bad=0
  last_bad=""
  while :; do
    LOCK_TOKEN="$$ $(date +%s) ${RANDOM}${RANDOM}"
    if ( set -o noclobber; printf '%s\n' "$LOCK_TOKEN" > "$lock" ) 2>/dev/null; then
      break
    fi
    tries=$((tries + 1))
    [[ "$tries" -le "$max_tries" ]] || die "Timed out after ${wait_secs}s waiting for lock $lock (holder: $(cat -- "$lock" 2>/dev/null || echo '?'))"
    content="$(cat -- "$lock" 2>/dev/null || true)"
    if [[ "$content" =~ ^([0-9]+)\ ([0-9]+)(\ |$) ]]; then
      same_bad=0
      holder_pid="${BASH_REMATCH[1]}"
      holder_ts="${BASH_REMATCH[2]}"
      if ! pid_alive "$holder_pid" || (( $(date +%s) - holder_ts > stale_secs )); then
        break_stale_lock "$content"
        continue
      fi
    elif [[ -e "$lock" ]]; then
      # Empty or malformed: the holder may be mid-write; break only if it persists
      if [[ "$content" == "$last_bad" ]]; then same_bad=$((same_bad + 1)); else same_bad=0; fi
      last_bad="$content"
      if [[ "$same_bad" -ge 20 ]]; then
        break_stale_lock "$content"
        same_bad=0
        continue
      fi
    fi
    sleep 0.1
  done
  LOCK_FILE="$lock"
  if [[ "$ROTATE" == true ]]; then
    rotate_bus
  else
    exec 9>>"$BUS"
    write_entry
    exec 9>&-
  fi
  release_lock
fi

if [[ "$ROTATE" == true ]]; then
  echo "$ROTATE_MSG"
else
  echo "$HEADER_WRITTEN"
fi
