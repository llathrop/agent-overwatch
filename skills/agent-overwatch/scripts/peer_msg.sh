#!/usr/bin/env bash
set -euo pipefail

# -----------------------------------------------------------------------------
# Agent Overwatch — Peer control-plane message channel (peer_comms.jsonl)
#
# A tiny, append-only JSONL file (one compact JSON object per line) that carries
# short CONTROL messages between peers / subagents, kept separate from the heavy
# AGENT_BUS.md evidence log. Reading a few control lines costs far fewer tokens
# than scanning the whole bus.
#
# Subcommands:
#   send    Append one message line (atomic; flock or O_EXCL lockfile fallback).
#   read    Print matching lines (filters by --since/--to/--type/--tail).
#   rotate  Atomically keep only the last --keep records.
#
# Default file: <repo toplevel>/status/peer_comms.jsonl (0600; status/ made 0700
# if absent). --tmp uses /tmp/agent-overwatch/<uid>-<hash>/peer_comms.jsonl with
# strict ownership/symlink/permission checks. --file PATH overrides explicitly.
#
# Exit codes: 0 ok, 1 usage / IO / lock timeout, 2 refused (bad type, embedded
# newline, or a secret pattern in a scalar field — value never printed).
# -----------------------------------------------------------------------------

VALID_TYPES=("BRIEF" "CLAIM" "STATUS" "RESULT" "QA_REQ" "QA_VERDICT" "ACK" "HANDOFF" "HOLD" "VETO" "REDIRECT")

FROM=""
TO=""
MTYPE=""
SUMMARY=""
MODEL="${AO_MODEL:-}"
REF=""
EVIDENCE=""
FILE=""
USE_TMP=false
REPO_DIR="."
SINCE=""
TAIL_N=""
FILTER_TO=""
FILTER_TYPE=""
COMPACT=false
KEEP=200

show_help() {
  cat <<'EOF'
Agent Overwatch — peer control-plane message channel (peer_comms.jsonl)

Usage:
  peer_msg.sh send   --from ROLE --to LIST --type TYPE --summary TEXT
                     [--model MODEL] [--ref REF] [--evidence PATH]
                     [--file PATH | --tmp] [--repo DIR]
  peer_msg.sh read   [--file PATH | --tmp] [--repo DIR] [--since ID]
                     [--tail N] [--to ROLE] [--type TYPE] [--compact]
  peer_msg.sh rotate [--file PATH | --tmp] [--repo DIR] [--keep N]

Types: BRIEF CLAIM STATUS RESULT QA_REQ QA_VERDICT ACK HANDOFF HOLD VETO REDIRECT

File selection (same for every subcommand):
  (default)     <repo toplevel>/status/peer_comms.jsonl (status/ 0700, file 0600)
  --tmp         /tmp/agent-overwatch/<uid>-<hash>/peer_comms.jsonl (strict perms;
                refuses symlinks, wrong owner, or group/world access)
  --file PATH   explicit path (0600; refuses a symlink)
  --repo DIR    git repo used to resolve the default/--tmp path (default: .)

send emits one compact JSON object:
  {"ts":"...","id":"msg-...","from":"...","model":"...","to":["a","b"],
   "type":"...","ref":"...","summary":"...","evidence_ref":"..."}

Environment: PEER_MSG_LOCK_WAIT (default 30s), PEER_MSG_LOCK_STALE (60s),
PEER_MSG_NO_FLOCK=1 (force the O_EXCL lockfile fallback).

Exit codes: 0 ok, 1 usage / IO / lock timeout, 2 refused (bad type, embedded
newline, or secret pattern — value never printed).
EOF
}

die() { echo "[ERROR] $*" >&2; exit 1; }
refuse() { echo "[REFUSED] $*" >&2; exit 2; }

need_arg() {
  local opt="$1"; shift
  if [[ $# -lt 1 || "$1" == --* ]]; then
    die "Option ${opt} requires a value. Run '$0 --help' for usage."
  fi
}

[[ $# -ge 1 ]] || { show_help; exit 1; }
case "$1" in
  -h|--help) show_help; exit 0 ;;
  send|read|rotate) ACTION="$1"; shift ;;
  *) die "Unknown subcommand: $1 (expected send|read|rotate). Run '$0 --help'." ;;
esac

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) show_help; exit 0 ;;
    --from)     need_arg "$@"; FROM="$2"; shift 2 ;;
    --to)       need_arg "$@"; TO="$2"; shift 2 ;;
    --type)     need_arg "$@"; MTYPE="$2"; shift 2 ;;
    --summary)  need_arg "$@"; SUMMARY="$2"; shift 2 ;;
    --model)    need_arg "$@"; MODEL="$2"; shift 2 ;;
    --ref)      need_arg "$@"; REF="$2"; shift 2 ;;
    --evidence) need_arg "$@"; EVIDENCE="$2"; shift 2 ;;
    --file)     need_arg "$@"; FILE="$2"; shift 2 ;;
    --tmp)      USE_TMP=true; shift ;;
    --repo)     need_arg "$@"; REPO_DIR="$2"; shift 2 ;;
    --since)    need_arg "$@"; SINCE="$2"; shift 2 ;;
    --tail)     need_arg "$@"; TAIL_N="$2"; shift 2 ;;
    --to-filter) need_arg "$@"; FILTER_TO="$2"; shift 2 ;;
    --type-filter) need_arg "$@"; FILTER_TYPE="$2"; shift 2 ;;
    --compact)  COMPACT=true; shift ;;
    --keep)     need_arg "$@"; KEEP="$2"; shift 2 ;;
    *) die "Unknown argument: $1. Run '$0 --help' for usage." ;;
  esac
done

# For read, --to / --type act as filters (not required fields).
if [[ "$ACTION" == read ]]; then
  [[ -z "$FILTER_TO" ]] && FILTER_TO="$TO"
  [[ -z "$FILTER_TYPE" ]] && FILTER_TYPE="$MTYPE"
fi

[[ -n "$FILE" && "$USE_TMP" == true ]] && die "--file and --tmp are mutually exclusive"

# -----------------------------------------------------------------------------
# Secret refusal (same pattern library as bus_append.sh). Values are never shown.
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

secret_in() { # $1 = field label, $2 = value. refuse (exit 2) on a hit.
  local label="$1" val="$2" re
  for re in "${SECRET_REGEXES[@]}"; do
    if printf '%s\n' "$val" | grep -qE -e "$re" 2>/dev/null; then
      refuse "Secret pattern detected in ${label}; nothing written. Reference a variable name or path instead."
    fi
  done
  if printf '%s\n' "$val" | grep -qE -e "$PW_REGEX" 2>/dev/null \
     && ! printf '%s\n' "$val" | grep -qiE -e "$PW_PLACEHOLDER" 2>/dev/null; then
    refuse "Secret pattern detected in ${label}; nothing written. Reference a variable name or path instead."
  fi
}

no_newline() { # $1 = label, $2 = value
  if [[ "$2" == *$'\n'* || "$2" == *$'\r'* ]]; then
    refuse "${1} must be a single line (embedded newline rejected)"
  fi
}

# -----------------------------------------------------------------------------
# JSON string escaper. Uses python3 when present, else a self-contained bash/awk
# escaper. Both emit a JSON-safe string WITHOUT surrounding quotes.
# -----------------------------------------------------------------------------
json_escape() { # $1 = raw -> escaped (no quotes)
  if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$1" | python3 -c 'import json,sys; s=json.dumps(sys.stdin.read()); sys.stdout.write(s[1:-1])'
  else
    printf '%s' "$1" | awk '
      BEGIN {
        ORS = ""
        for (k = 0; k < 32; k++) ctl[sprintf("%c", k)] = k
      }
      {
        if (NR > 1) printf "\\n"      # a literal newline in the input
        n = length($0)
        for (i = 1; i <= n; i++) {
          c = substr($0, i, 1)
          if (c == "\\") printf "\\\\"
          else if (c == "\"") printf "\\\""
          else if (c == "\t") printf "\\t"
          else if (c in ctl) printf "\\u%04x", ctl[c]
          else printf "%s", c
        }
      }
    '
  fi
}

# -----------------------------------------------------------------------------
# File-path resolution + strict permission checks.
# -----------------------------------------------------------------------------
repo_hash() { # $1 = path -> 8 hex chars, portable
  local p="$1" h
  if command -v sha256sum >/dev/null 2>&1; then
    h="$(printf '%s' "$p" | sha256sum | cut -c1-8)"
  elif command -v shasum >/dev/null 2>&1; then
    h="$(printf '%s' "$p" | shasum -a 256 | cut -c1-8)"
  else
    # cksum is universally available; render its decimal CRC as 8 hex digits.
    local n
    n="$(printf '%s' "$p" | cksum | cut -d' ' -f1)"
    h="$(printf '%08x' $((n & 0xffffffff)))"
  fi
  printf '%s' "$h"
}

# Refuse a path/dir that is a symlink, not owned by us, or group/world accessible.
assert_safe_node() { # $1 = path (must exist)
  local p="$1"
  [[ ! -L "$p" ]] || refuse "Refusing: $p is a symlink"
  local owner mode
  # Owner name via stat (GNU: -c %U, BSD: -f %Su); never parses ls output.
  owner="$(stat -c '%U' -- "$p" 2>/dev/null || stat -f '%Su' -- "$p" 2>/dev/null || echo "")"
  local me
  me="$(id -un 2>/dev/null || echo "")"
  if [[ -n "$me" && -n "$owner" && "$owner" != "$me" ]]; then
    refuse "Refusing: $p is not owned by $me"
  fi
  # Octal mode via stat (GNU: -c %a, BSD: -f %Lp); fall back to a perms string test.
  mode="$(stat -c '%a' -- "$p" 2>/dev/null || stat -f '%Lp' -- "$p" 2>/dev/null || echo "")"
  if [[ -n "$mode" ]]; then
    local grp_other="${mode: -2}"
    [[ "$grp_other" == "00" ]] || refuse "Refusing: $p is group/world accessible (mode $mode)"
  fi
}

TOPLEVEL=""
resolve_file() {
  if [[ -n "$FILE" ]]; then
    return 0
  fi
  if [[ "$USE_TMP" == true ]]; then
    local uid base dir
    uid="$(id -u 2>/dev/null || echo 0)"
    local abs
    abs="$(cd "$REPO_DIR" 2>/dev/null && pwd || printf '%s' "$REPO_DIR")"
    base="/tmp/agent-overwatch/${uid}-$(repo_hash "$abs")"
    FILE="$base/peer_comms.jsonl"
    return 0
  fi
  [[ -d "$REPO_DIR" ]] || die "--repo directory does not exist: $REPO_DIR"
  TOPLEVEL="$(git -C "$REPO_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
  [[ -n "$TOPLEVEL" ]] || TOPLEVEL="$(cd "$REPO_DIR" && pwd)"
  FILE="$TOPLEVEL/status/peer_comms.jsonl"
}

# Create the parent dir and file with the right modes, then assert safety.
ensure_file_for_write() {
  local dir
  dir="$(dirname "$FILE")"
  if [[ "$USE_TMP" == true ]]; then
    # Create /tmp/agent-overwatch and the per-repo dir as 0700, checking each hop.
    local parent="/tmp/agent-overwatch"
    if [[ ! -e "$parent" ]]; then
      mkdir -m 700 -- "$parent" 2>/dev/null || mkdir -- "$parent" || die "cannot create $parent"
      chmod 700 -- "$parent" 2>/dev/null || true
    fi
    assert_safe_node "$parent"
    if [[ ! -e "$dir" ]]; then
      mkdir -m 700 -- "$dir" 2>/dev/null || mkdir -- "$dir" || die "cannot create $dir"
      chmod 700 -- "$dir" 2>/dev/null || true
    fi
    assert_safe_node "$dir"
  else
    [[ -d "$dir" ]] || mkdir -p -- "$dir" || die "cannot create $dir"
    [[ -L "$dir" ]] && refuse "Refusing: $dir is a symlink"
  fi
  if [[ ! -e "$FILE" ]]; then
    ( umask 077; : > "$FILE" ) || die "cannot create $FILE"
  fi
  [[ -L "$FILE" ]] && refuse "Refusing: $FILE is a symlink"
  chmod 600 -- "$FILE" 2>/dev/null || true
  if [[ "$USE_TMP" == true ]]; then assert_safe_node "$FILE"; fi
  [[ -w "$FILE" ]] || die "file is not writable: $FILE"
}

# For read/rotate the file may legitimately not exist yet.
ensure_file_for_read() {
  if [[ -L "$FILE" ]]; then refuse "Refusing: $FILE is a symlink"; fi
  return 0
}

# -----------------------------------------------------------------------------
# Locking: flock when available, else an O_EXCL lockfile (bash noclobber), with a
# bounded wait and stale reaping. Mirrors bus_append.sh so the same hosts work.
# -----------------------------------------------------------------------------
LOCK_FILE=""
LOCK_TOKEN=""
BREAK_FILE=""
release_lock() {
  if [[ -n "$LOCK_FILE" && "$(cat -- "$LOCK_FILE" 2>/dev/null || true)" == "$LOCK_TOKEN" ]]; then
    rm -f -- "$LOCK_FILE"
  fi
  LOCK_FILE=""
}
cleanup() {
  release_lock
  [[ -n "$BREAK_FILE" ]] && rm -f -- "$BREAK_FILE"
  return 0
}
trap cleanup EXIT

pid_alive() {
  kill -0 "$1" 2>/dev/null && return 0
  command -v ps >/dev/null 2>&1 && ps -p "$1" >/dev/null 2>&1 && return 0
  return 1
}

# run_with_lock FD-REDIRECTED-FUNCTION: executes "$@" while holding the lock on
# $FILE. The work function uses >>"$FILE" or rewrites $FILE itself.
acquire_lock() {
  local lock="${FILE}.lock"
  if [[ "${PEER_MSG_NO_FLOCK:-0}" != 1 ]] && command -v flock >/dev/null 2>&1; then
    local wait tries=0
    wait="${PEER_MSG_LOCK_WAIT:-30}"
    [[ "$wait" =~ ^[0-9]+$ ]] || die "PEER_MSG_LOCK_WAIT must be an integer"
    exec 9>>"$lock"
    until flock -n -x 9 2>/dev/null; do
      tries=$((tries + 1))
      [[ "$tries" -le $((wait * 10)) ]] || die "Timed out after ${wait}s waiting for lock on $FILE"
      sleep 0.1
    done
    LOCK_KIND=flock
    return 0
  fi
  local stale wait max_tries tries=0 same_bad=0 last_bad="" content
  stale="${PEER_MSG_LOCK_STALE:-60}"
  wait="${PEER_MSG_LOCK_WAIT:-30}"
  [[ "$stale" =~ ^[0-9]+$ && "$wait" =~ ^[0-9]+$ ]] || die "PEER_MSG_LOCK_STALE / PEER_MSG_LOCK_WAIT must be integers"
  max_tries=$((wait * 10))
  break_stale_lock() { # $1 = content judged stale
    local brk="${lock}.break" moved="${lock}.stale.$$" bpid
    if ! ( set -o noclobber; printf '%s\n' "$$" > "$brk" ) 2>/dev/null; then
      bpid="$(cat -- "$brk" 2>/dev/null || true)"
      if [[ "$bpid" =~ ^[0-9]+$ ]] && ! pid_alive "$bpid"; then rm -f -- "$brk"; fi
      return 0
    fi
    BREAK_FILE="$brk"
    if [[ "$(cat -- "$lock" 2>/dev/null || true)" == "$1" ]] && mv -f -- "$lock" "$moved" 2>/dev/null; then
      if [[ "$(cat -- "$moved" 2>/dev/null || true)" == "$1" ]]; then
        echo "[WARN] Broke stale lock $lock" >&2
      else
        ( set -o noclobber; cat -- "$moved" > "$lock" ) 2>/dev/null || true
      fi
      rm -f -- "$moved"
    fi
    rm -f -- "$brk"
    BREAK_FILE=""
  }
  while :; do
    LOCK_TOKEN="$$ $(date +%s) ${RANDOM}${RANDOM}"
    if ( set -o noclobber; printf '%s\n' "$LOCK_TOKEN" > "$lock" ) 2>/dev/null; then
      LOCK_FILE="$lock"; LOCK_KIND=excl; return 0
    fi
    tries=$((tries + 1))
    [[ "$tries" -le "$max_tries" ]] || die "Timed out after ${wait}s waiting for lock $lock"
    content="$(cat -- "$lock" 2>/dev/null || true)"
    if [[ "$content" =~ ^([0-9]+)\ ([0-9]+)(\ |$) ]]; then
      same_bad=0
      local hpid="${BASH_REMATCH[1]}" hts="${BASH_REMATCH[2]}"
      if ! pid_alive "$hpid" || (( $(date +%s) - hts > stale )); then
        break_stale_lock "$content"; continue
      fi
    elif [[ -e "$lock" ]]; then
      if [[ "$content" == "$last_bad" ]]; then same_bad=$((same_bad + 1)); else same_bad=0; fi
      last_bad="$content"
      if [[ "$same_bad" -ge 20 ]]; then break_stale_lock "$content"; same_bad=0; continue; fi
    fi
    sleep 0.1
  done
}
LOCK_KIND=""
release_any_lock() {
  if [[ "$LOCK_KIND" == flock ]]; then
    exec 9>&- 2>/dev/null || true
    rm -f -- "${FILE}.lock" 2>/dev/null || true
  else
    release_lock
  fi
}

# -----------------------------------------------------------------------------
# send
# -----------------------------------------------------------------------------
do_send() {
  [[ -n "$FROM" ]] || die "--from is required"
  [[ -n "$TO" ]] || die "--to is required"
  [[ -n "$MTYPE" ]] || die "--type is required"
  [[ -n "$SUMMARY" ]] || die "--summary is required"

  local ok=false t
  for t in "${VALID_TYPES[@]}"; do [[ "$MTYPE" == "$t" ]] && ok=true; done
  [[ "$ok" == true ]] || refuse "Invalid --type '$MTYPE'. Valid: ${VALID_TYPES[*]}"

  no_newline "--from" "$FROM"
  no_newline "--to" "$TO"
  no_newline "--summary" "$SUMMARY"
  no_newline "--model" "$MODEL"
  no_newline "--ref" "$REF"
  no_newline "--evidence" "$EVIDENCE"

  secret_in "summary" "$SUMMARY"
  secret_in "ref" "$REF"
  secret_in "evidence" "$EVIDENCE"

  if [[ -n "$MODEL" ]]; then
    [[ "$MODEL" =~ ^[A-Za-z0-9._:/-]{1,64}$ ]] || die "--model must match ^[A-Za-z0-9._:/-]{1,64}$"
  fi

  # Build the "to" JSON array by splitting on commas.
  local to_json="" first=true item
  local IFS=','
  for item in $TO; do
    item="${item# }"; item="${item% }"
    [[ -n "$item" ]] || continue
    if [[ "$first" == true ]]; then first=false; else to_json+=","; fi
    to_json+="\"$(json_escape "$item")\""
  done
  unset IFS

  local ts id
  ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  id="msg-$(date -u +%s)-$$-${RANDOM}"

  local line
  line="{\"ts\":\"${ts}\",\"id\":\"${id}\",\"from\":\"$(json_escape "$FROM")\",\"model\":\"$(json_escape "$MODEL")\",\"to\":[${to_json}],\"type\":\"${MTYPE}\",\"ref\":\"$(json_escape "$REF")\",\"summary\":\"$(json_escape "$SUMMARY")\",\"evidence_ref\":\"$(json_escape "$EVIDENCE")\"}"

  resolve_file
  ensure_file_for_write
  acquire_lock
  printf '%s\n' "$line" >> "$FILE"
  release_any_lock
  chmod 600 -- "$FILE" 2>/dev/null || true
  echo "$id"
}

# -----------------------------------------------------------------------------
# read
# -----------------------------------------------------------------------------
# Extract a top-level JSON string value for KEY from a single compact line.
json_field() { # $1 = line, $2 = key
  printf '%s' "$1" | sed -n "s/.*\"$2\":\"\\([^\"]*\\)\".*/\\1/p" | head -n1
}

do_read() {
  resolve_file
  ensure_file_for_read
  [[ -f "$FILE" ]] || return 0

  if [[ -n "$TAIL_N" ]]; then
    [[ "$TAIL_N" =~ ^[0-9]+$ ]] || die "--tail must be a non-negative integer"
  fi

  local tmp line id since_seen=false matched=""
  # Collect matching lines (respecting --since / --to / --type) preserving order.
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" ]] || continue
    [[ "$line" == \{* ]] || continue
    if [[ -n "$SINCE" ]]; then
      if [[ "$since_seen" != true ]]; then
        id="$(json_field "$line" id)"
        if [[ "$id" == "$SINCE" ]]; then since_seen=true; fi
        continue
      fi
    fi
    if [[ -n "$FILTER_TYPE" ]]; then
      [[ "$(json_field "$line" type)" == "$FILTER_TYPE" ]] || continue
    fi
    if [[ -n "$FILTER_TO" ]]; then
      # match recipient inside the "to":[...] array
      printf '%s' "$line" | grep -qE "\"to\":\\[[^]]*\"$FILTER_TO\"" || continue
    fi
    matched+="${line}"$'\n'
  done < "$FILE"

  [[ -n "$matched" ]] || return 0

  if [[ -n "$TAIL_N" ]]; then
    matched="$(printf '%s' "$matched" | tail -n "$TAIL_N")"
    matched="${matched}"$'\n'
  fi

  if [[ "$COMPACT" == true ]]; then
    # [ts] id from->to TYPE ref | summary (evidence)
    printf '%s' "$matched" | while IFS= read -r line || [[ -n "$line" ]]; do
      [[ -n "$line" ]] || continue
      local c_ts c_id c_from c_type c_ref c_sum c_ev c_to
      c_ts="$(json_field "$line" ts)"
      c_id="$(json_field "$line" id)"
      c_from="$(json_field "$line" from)"
      c_type="$(json_field "$line" type)"
      c_ref="$(json_field "$line" ref)"
      c_sum="$(json_field "$line" summary)"
      c_ev="$(json_field "$line" evidence_ref)"
      c_to="$(printf '%s' "$line" | sed -n 's/.*"to":\[\([^]]*\)\].*/\1/p' | tr -d '"')"
      local ev_part=""
      [[ -n "$c_ev" ]] && ev_part=" (${c_ev})"
      printf '[%s] %s %s->%s %s %s | %s%s\n' \
        "$c_ts" "$c_id" "$c_from" "$c_to" "$c_type" "$c_ref" "$c_sum" "$ev_part"
    done
  else
    printf '%s' "$matched"
  fi
  return 0
}

# -----------------------------------------------------------------------------
# rotate
# -----------------------------------------------------------------------------
do_rotate() {
  [[ "$KEEP" =~ ^[0-9]+$ ]] || die "--keep must be a non-negative integer"
  resolve_file
  ensure_file_for_read
  [[ -f "$FILE" ]] || return 0
  acquire_lock
  local dir tmp
  dir="$(dirname "$FILE")"
  tmp="$(mktemp "$dir/.peer_comms.jsonl.XXXXXX")" || { release_any_lock; die "mktemp failed in $dir"; }
  chmod 600 -- "$tmp" 2>/dev/null || true
  if ! tail -n "$KEEP" -- "$FILE" > "$tmp" || ! mv -f -- "$tmp" "$FILE"; then
    rm -f -- "$tmp"; release_any_lock; die "failed to rotate $FILE"
  fi
  chmod 600 -- "$FILE" 2>/dev/null || true
  release_any_lock
}

case "$ACTION" in
  send)   do_send ;;
  read)   do_read ;;
  rotate) do_rotate ;;
esac
