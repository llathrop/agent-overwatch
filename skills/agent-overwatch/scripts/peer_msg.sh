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
#   peers   Summarize each peer's latest activity and liveness state.
#
# Default file: <repo toplevel>/status/peer_comms.jsonl (0600; status/ made 0700
# if absent). --tmp uses $PEER_MSG_TMP_ROOT/<uid>-<hash>/peer_comms.jsonl with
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
STALE=10
OFFLINE=""
if [[ -z "${PEER_MSG_TMP_ROOT+x}" ]]; then
  PEER_MSG_TMP_ROOT="/tmp/agent-overwatch"
fi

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
  peer_msg.sh peers  [--file PATH | --tmp] [--repo DIR]
                     [--stale MIN] [--offline MIN]

Types: BRIEF CLAIM STATUS RESULT QA_REQ QA_VERDICT ACK HANDOFF HOLD VETO REDIRECT

File selection (same for every subcommand):
  (default)     <repo toplevel>/status/peer_comms.jsonl (status/ 0700, file 0600)
  --tmp         $PEER_MSG_TMP_ROOT/<uid>-<hash>/peer_comms.jsonl (strict perms;
                refuses symlinks, wrong owner, or group/world access)
  --file PATH   explicit path (0600; refuses a symlink)
  --repo DIR    git repo used to resolve the default/--tmp path (default: .)

send emits one compact JSON object:
  {"ts":"...","id":"msg-...","from":"...","model":"...","to":["a","b"],
   "type":"...","ref":"...","summary":"...","evidence_ref":"..."}

Environment: PEER_MSG_LOCK_WAIT (default 30s), PEER_MSG_LOCK_STALE (60s),
PEER_MSG_NO_FLOCK=1 (force the O_EXCL lockfile fallback),
PEER_MSG_TMP_ROOT (default /tmp/agent-overwatch), PEER_MSG_NOW_EPOCH (epoch override).

Exit codes: 0 ok, 1 usage / IO / lock timeout, 2 refused (bad type, embedded
newline, or secret pattern — value never printed).
EOF
}

die() { echo "[ERROR] $*" >&2; exit 1; }
refuse() { echo "[REFUSED] $*" >&2; exit 2; }
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

need_arg() {
  local opt="$1"; shift
  if [[ $# -lt 1 || -z "$1" || "$1" == --* ]]; then
    die "Option ${opt} requires a value. Run '$0 --help' for usage."
  fi
}

[[ $# -ge 1 ]] || { show_help; exit 1; }
case "$1" in
  -h|--help) show_help; exit 0 ;;
  send|read|rotate|peers) ACTION="$1"; shift ;;
  *) die "Unknown subcommand: $1 (expected send|read|rotate|peers). Run '$0 --help'." ;;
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
    --stale)    need_arg "$@"; STALE="$2"; shift 2 ;;
    --offline)  need_arg "$@"; OFFLINE="$2"; shift 2 ;;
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

has_secret() { # $1 = value -> 0 if a secret pattern matches
  local val="$1" re
  for re in "${SECRET_REGEXES[@]}"; do
    if printf '%s\n' "$val" | grep -qE -e "$re" 2>/dev/null; then
      return 0
    fi
  done
  if printf '%s\n' "$val" | grep -qE -e "$PW_REGEX" 2>/dev/null \
     && ! printf '%s\n' "$val" | grep -qiE -e "$PW_PLACEHOLDER" 2>/dev/null; then
    return 0
  fi
  return 1
}

secret_in() { # $1 = field label, $2 = value. refuse (exit 2) on a hit.
  if has_secret "$2"; then
    refuse "Secret pattern detected in ${1}; nothing written. Reference a variable name or path instead."
  fi
}

no_newline() { # $1 = label, $2 = value
  if [[ "$2" == *$'\n'* || "$2" == *$'\r'* ]]; then
    refuse "${1} must be a single line (embedded newline rejected)"
  fi
}

validate_tmp_root() {
  [[ -n "$PEER_MSG_TMP_ROOT" ]] || refuse "PEER_MSG_TMP_ROOT must not be empty"
  no_newline "PEER_MSG_TMP_ROOT" "$PEER_MSG_TMP_ROOT"
  [[ "$PEER_MSG_TMP_ROOT" == /* ]] || refuse "PEER_MSG_TMP_ROOT must be an absolute path"
  while [[ "$PEER_MSG_TMP_ROOT" == *//* ]]; do
    PEER_MSG_TMP_ROOT="${PEER_MSG_TMP_ROOT/\/\///}"
  done
  while [[ "$PEER_MSG_TMP_ROOT" != "/" && "$PEER_MSG_TMP_ROOT" == */ ]]; do
    PEER_MSG_TMP_ROOT="${PEER_MSG_TMP_ROOT%/}"
  done
  [[ "$PEER_MSG_TMP_ROOT" != "/" ]] || refuse "PEER_MSG_TMP_ROOT must not be '/'"
  case "/${PEER_MSG_TMP_ROOT}/" in
    */../*|*/./*)
      refuse "PEER_MSG_TMP_ROOT must not contain '.' or '..' components"
      ;;
  esac

  local root_parent phys_parent sys_name
  root_parent="$(dirname -- "$PEER_MSG_TMP_ROOT")"
  [[ -d "$root_parent" ]] || refuse "Refusing: PEER_MSG_TMP_ROOT parent does not exist: $root_parent"

  sys_name="$(uname -s 2>/dev/null || echo "")"
  if [[ -L "$root_parent" ]]; then
    if [[ "$sys_name" != "Darwin" || "$root_parent" != "/tmp" ]]; then
      refuse "Refusing: PEER_MSG_TMP_ROOT parent is a symlink: $root_parent"
    fi
  fi

  phys_parent="$(cd -P -- "$root_parent" 2>/dev/null && pwd -P)" || refuse "Refusing: cannot resolve physical parent of PEER_MSG_TMP_ROOT: $root_parent"
  if [[ "$phys_parent" != "$root_parent" ]]; then
    if [[ "$sys_name" == "Darwin" && ( "$root_parent" == "/tmp" || "$root_parent" == /var/folders/* ) && "$phys_parent" == "/private${root_parent}" ]]; then
      :
    else
      refuse "Refusing: PEER_MSG_TMP_ROOT has symlinked ancestor ($root_parent -> $phys_parent)"
    fi
  fi

  local p_uid my_uid p_mode mode_num
  p_uid="$(stat -c '%u' -- "$phys_parent" 2>/dev/null || stat -f '%u' -- "$phys_parent" 2>/dev/null || echo "")"
  my_uid="$(id -u 2>/dev/null || echo "")"
  if [[ -z "$p_uid" || -z "$my_uid" ]]; then
    refuse "Refusing: cannot verify ownership of PEER_MSG_TMP_ROOT parent: $root_parent"
  fi
  if [[ "$p_uid" != "$my_uid" && "$p_uid" != "0" ]]; then
    refuse "Refusing: PEER_MSG_TMP_ROOT parent $root_parent is not owned by current user or root"
  fi

  p_mode="$(stat -c '%a' -- "$phys_parent" 2>/dev/null || stat -f '%Mp%Lp' -- "$phys_parent" 2>/dev/null || echo "")"
  if [[ -z "$p_mode" || ! "$p_mode" =~ ^[0-7]+$ ]]; then
    refuse "Refusing: cannot verify permissions of PEER_MSG_TMP_ROOT parent: $root_parent"
  fi
  mode_num=$((8#$p_mode))
  if (( (mode_num & 8#022) != 0 )) && [[ ! -k "$phys_parent" ]]; then
    refuse "Refusing: PEER_MSG_TMP_ROOT parent $root_parent is group/world-writable without sticky bit (mode $p_mode)"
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
DEFAULT_PATH=false
resolve_file() {
  if [[ -n "$FILE" ]]; then
    return 0
  fi
  if [[ "$USE_TMP" == true ]]; then
    validate_tmp_root
    local uid base
    uid="$(id -u 2>/dev/null || echo 0)"
    local abs
    abs="$(cd "$REPO_DIR" 2>/dev/null && pwd || printf '%s' "$REPO_DIR")"
    base="${PEER_MSG_TMP_ROOT}/${uid}-$(repo_hash "$abs")"
    FILE="$base/peer_comms.jsonl"
    return 0
  fi
  [[ -d "$REPO_DIR" ]] || die "--repo directory does not exist: $REPO_DIR"
  TOPLEVEL="$(git -C "$REPO_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
  [[ -n "$TOPLEVEL" ]] || TOPLEVEL="$(cd "$REPO_DIR" && pwd)"
  FILE="$TOPLEVEL/status/peer_comms.jsonl"
  DEFAULT_PATH=true
}

# Create the parent dir and file with the right modes, then assert safety.
ensure_file_for_write() {
  local dir
  dir="$(dirname "$FILE")"
  if [[ "$USE_TMP" == true ]]; then
    validate_tmp_root
    # Create $PEER_MSG_TMP_ROOT and the per-repo dir as 0700, checking each hop.
    local parent="$PEER_MSG_TMP_ROOT"
    [[ ! -L "$parent" ]] || refuse "Refusing: $parent is a symlink"
    if [[ ! -e "$parent" ]]; then
      mkdir -m 700 -- "$parent" 2>/dev/null || mkdir -- "$parent" || die "cannot create $parent"
      chmod 700 -- "$parent" 2>/dev/null || true
    fi
    assert_safe_node "$parent"
    [[ ! -L "$dir" ]] || refuse "Refusing: $dir is a symlink"
    if [[ ! -e "$dir" ]]; then
      mkdir -m 700 -- "$dir" 2>/dev/null || mkdir -- "$dir" || die "cannot create $dir"
      chmod 700 -- "$dir" 2>/dev/null || true
    fi
    assert_safe_node "$dir"
  else
    [[ ! -L "$dir" ]] || refuse "Refusing: $dir is a symlink"
    if [[ ! -d "$dir" ]]; then
      mkdir -p -- "$dir" || die "cannot create $dir"
      if [[ "$DEFAULT_PATH" == true ]]; then
        chmod 700 -- "$dir" 2>/dev/null || true
      fi
    fi
    [[ ! -L "$dir" ]] || refuse "Refusing: $dir is a symlink"
  fi
  if [[ ! -e "$FILE" ]]; then
    ( umask 077; : > "$FILE" ) || die "cannot create $FILE"
  fi
  [[ -L "$FILE" ]] && refuse "Refusing: $FILE is a symlink"
  chmod 600 -- "$FILE" 2>/dev/null || true
  if [[ "$USE_TMP" == true ]]; then assert_safe_node "$FILE"; fi
  [[ -w "$FILE" ]] || die "file is not writable: $FILE"
}

# For read/rotate/peers the file may legitimately not exist yet, but any existing
# node (or dangling symlink) along the path must pass safety checks.
ensure_file_for_read() {
  local dir
  dir="$(dirname "$FILE")"
  if [[ "$USE_TMP" == true ]]; then
    validate_tmp_root
    local parent="$PEER_MSG_TMP_ROOT"
    if [[ -L "$parent" || -e "$parent" ]]; then
      assert_safe_node "$parent"
    fi
    if [[ -L "$dir" || -e "$dir" ]]; then
      assert_safe_node "$dir"
    fi
    if [[ -L "$FILE" || -e "$FILE" ]]; then
      assert_safe_node "$FILE"
    fi
  else
    [[ ! -L "$dir" ]] || refuse "Refusing: $dir is a symlink"
    [[ ! -L "$FILE" ]] || refuse "Refusing: $FILE is a symlink"
  fi
  return 0
}

# -----------------------------------------------------------------------------
# Locking: flock when available (on ${FILE}.flock, never unlinked), else an
# O_EXCL lockfile (${FILE}.excl.lock, bash noclobber), with a bounded wait and
# stale reaping. Separating the two filenames and never unlinking .flock avoids
# inode-replacement races between waiters.
# -----------------------------------------------------------------------------
LOCK_FILE=""
LOCK_TOKEN=""
BREAK_FILE=""
LOCK_KIND=""
release_lock() {
  if [[ -n "$LOCK_FILE" && "$(cat -- "$LOCK_FILE" 2>/dev/null || true)" == "$LOCK_TOKEN" ]]; then
    rm -f -- "$LOCK_FILE"
  fi
  LOCK_FILE=""
}
release_any_lock() {
  if [[ "$LOCK_KIND" == flock ]]; then
    exec 9>&- 2>/dev/null || true
    LOCK_KIND=""
  else
    release_lock
    LOCK_KIND=""
  fi
}
cleanup() {
  release_any_lock
  [[ -n "$BREAK_FILE" ]] && rm -f -- "$BREAK_FILE"
  return 0
}
trap cleanup EXIT

pid_alive() {
  kill -0 "$1" 2>/dev/null && return 0
  command -v ps >/dev/null 2>&1 && ps -p "$1" >/dev/null 2>&1 && return 0
  return 1
}

acquire_lock() {
  if [[ "${PEER_MSG_NO_FLOCK:-0}" != 1 ]] && command -v flock >/dev/null 2>&1; then
    local flock_file="${FILE}.flock" wait tries=0 old_umask
    [[ ! -L "$flock_file" ]] || refuse "Refusing: $flock_file is a symlink"
    wait="${PEER_MSG_LOCK_WAIT:-30}"
    [[ "$wait" =~ ^[0-9]+$ ]] || die "PEER_MSG_LOCK_WAIT must be an integer"
    old_umask="$(umask)"
    umask 077
    exec 9>>"$flock_file"
    umask "$old_umask"
    if [[ "$USE_TMP" == true ]]; then assert_safe_node "$flock_file"; fi
    until flock -n -x 9 2>/dev/null; do
      tries=$((tries + 1))
      [[ "$tries" -le $((wait * 10)) ]] || die "Timed out after ${wait}s waiting for lock on $FILE"
      sleep 0.1
    done
    LOCK_KIND=flock
    return 0
  fi
  local lock="${FILE}.excl.lock"
  [[ ! -L "$lock" ]] || refuse "Refusing: $lock is a symlink"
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
    if ( umask 077; set -o noclobber; printf '%s\n' "$LOCK_TOKEN" > "$lock" ) 2>/dev/null; then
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

  secret_in "from" "$FROM"
  secret_in "to" "$TO"
  secret_in "model" "$MODEL"
  secret_in "summary" "$SUMMARY"
  secret_in "ref" "$REF"
  secret_in "evidence" "$EVIDENCE"

  if [[ -n "$MODEL" ]]; then
    [[ "$MODEL" =~ ^[A-Za-z0-9._:/-]{1,64}$ ]] || die "--model must match ^[A-Za-z0-9._:/-]{1,64}$"
  fi

  # Build the "to" JSON array by splitting on commas (no pathname globbing).
  local to_json="" first=true item
  local -a to_items=()
  IFS=',' read -r -a to_items <<< "$TO"
  for item in ${to_items[@]+"${to_items[@]}"}; do
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    [[ -n "$item" ]] || continue
    if [[ "$first" == true ]]; then first=false; else to_json+=","; fi
    to_json+="\"$(json_escape "$item")\""
  done
  [[ -n "$to_json" ]] || die "--to must contain at least one recipient"

  if [[ "$MTYPE" == "QA_REQ" ]]; then
    local has_qa=false lower_item
    for item in ${to_items[@]+"${to_items[@]}"}; do
      item="${item#"${item%%[![:space:]]*}"}"
      item="${item%"${item##*[![:space:]]}"}"
      [[ -n "$item" ]] || continue
      lower_item="$(lower "$item")"
      if [[ "$lower_item" == *qa* ]]; then
        has_qa=true
        break
      fi
    done
    if [[ "$has_qa" == false ]]; then
      echo "[WARN] QA_REQ addressed to '${TO}' (no recipient contains 'qa'); bus_append.sh requires 'qa' in --from for verdicts — prefer addressing a qa-named peer (e.g. claude-qa-peer)." >&2
    fi
  fi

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
# POSIX awk top-level JSON object parser (fallback when python3 is absent).
# Respects \" and \\ escapes and top-level nesting so forged key/value strings
# inside summary (e.g. "type":"HOLD") never match, and filters --to literally.
read -r -d '' PEER_JSON_AWK <<'AWK_EOF' || true
function hexval(h,   i, c, v, res) {
  res = 0
  for (i = 1; i <= length(h); i++) {
    c = substr(h, i, 1)
    v = index("0123456789abcdef", tolower(c)) - 1
    if (v < 0) return -1
    res = res * 16 + v
  }
  return res
}
function skip_ws(s, p,   len, c) {
  len = length(s)
  while (p <= len) {
    c = substr(s, p, 1)
    if (c != " " && c != "\t" && c != "\r" && c != "\n") break
    p++
  }
  return p
}
function parse_str(s, p,   len, out, c, e, h, cp) {
  len = length(s)
  p++
  out = ""
  while (p <= len) {
    c = substr(s, p, 1)
    if (c == "\"") { g_pos = p + 1; return out }
    if (c == "\\") {
      p++
      if (p > len) break
      e = substr(s, p, 1)
      if (e == "\"" || e == "\\" || e == "/") out = out e
      else if (e == "b") out = out "\b"
      else if (e == "f") out = out "\f"
      else if (e == "n") out = out "\n"
      else if (e == "r") out = out "\r"
      else if (e == "t") out = out "\t"
      else if (e == "u" && p + 4 <= len) {
        h = substr(s, p + 1, 4)
        cp = hexval(h)
        if (cp > 0 && cp < 128) out = out sprintf("%c", cp)
        else if (cp >= 128 && cp < 2048) out = out sprintf("%c%c", 192 + int(cp/64), 128 + (cp % 64))
        else if (cp >= 2048) out = out sprintf("%c%c%c", 224 + int(cp/4096), 128 + (int(cp/64) % 64), 128 + (cp % 64))
        p += 4
      } else {
        out = out e
      }
      p++
    } else {
      out = out c
      p++
    }
  }
  g_pos = p
  return out
}
function skip_val(s, p,   len, c, depth) {
  len = length(s)
  p = skip_ws(s, p)
  if (p > len) { g_pos = p; return }
  c = substr(s, p, 1)
  if (c == "\"") { parse_str(s, p); return }
  if (c == "{" || c == "[") {
    depth = 0
    while (p <= len) {
      c = substr(s, p, 1)
      if (c == "\"") { parse_str(s, p); p = g_pos; continue }
      if (c == "{" || c == "[") depth++
      else if (c == "}" || c == "]") {
        depth--
        if (depth == 0) { g_pos = p + 1; return }
      }
      p++
    }
    g_pos = p
    return
  }
  while (p <= len) {
    c = substr(s, p, 1)
    if (c == "," || c == "}" || c == "]" || c == " " || c == "\t" || c == "\r" || c == "\n") break
    p++
  }
  g_pos = p
}
function parse_to_array(s, p,   len, c, elem, count, csv) {
  len = length(s)
  p++
  count = 0
  csv = ""
  delete to_elems
  while (p <= len) {
    p = skip_ws(s, p)
    if (p > len) break
    c = substr(s, p, 1)
    if (c == "]") { g_pos = p + 1; to_count = count; return csv }
    if (c == ",") { p++; continue }
    if (c == "\"") {
      elem = parse_str(s, p)
      p = g_pos
      count++
      to_elems[count] = elem
      csv = (count == 1) ? elem : (csv "," elem)
    } else {
      skip_val(s, p)
      p = g_pos
    }
  }
  g_pos = p
  to_count = count
  return csv
}
function parse_obj(s,   len, p, c, k, v) {
  delete fields
  delete to_elems
  to_count = 0
  len = length(s)
  p = skip_ws(s, 1)
  if (p > len || substr(s, p, 1) != "{") return 0
  p++
  while (p <= len) {
    p = skip_ws(s, p)
    if (p > len) break
    c = substr(s, p, 1)
    if (c == "}") return 1
    if (c == ",") { p++; continue }
    if (c != "\"") return 0
    k = parse_str(s, p)
    p = skip_ws(s, g_pos)
    if (p > len || substr(s, p, 1) != ":") return 0
    p = skip_ws(s, p + 1)
    if (p > len) return 0
    c = substr(s, p, 1)
    if (c == "\"") {
      v = parse_str(s, p)
      p = g_pos
      fields[k] = v
    } else if (c == "[" && k == "to") {
      fields[k] = parse_to_array(s, p)
      p = g_pos
    } else {
      skip_val(s, p)
      p = g_pos
    }
  }
  return 0
}
function clean_str(v) {
  gsub(/[\r\n]/, " ", v)
  return v
}
function is_leap(y) {
  return (y % 4 == 0 && (y % 100 != 0 || y % 400 == 0))
}
function days_from_civil(y, m, d,   era, yoe, doy, doe) {
  if (m <= 2) y -= 1
  era = (y >= 0) ? int(y / 400) : int((y - 399) / 400)
  yoe = y - era * 400
  doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1
  doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
  return era * 146097 + doe - 719468
}
function iso_to_epoch(ts,   y, m, d, hh, mm, ss, md) {
  if (ts !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][T ][0-9][0-9]:[0-9][0-9]:[0-9][0-9](Z| UTC)?$/) return -1
  y = substr(ts, 1, 4) + 0
  m = substr(ts, 6, 2) + 0
  d = substr(ts, 9, 2) + 0
  hh = substr(ts, 12, 2) + 0
  mm = substr(ts, 15, 2) + 0
  ss = substr(ts, 18, 2) + 0
  if (m < 1 || m > 12 || d < 1 || hh > 23 || mm > 59 || ss > 60) return -1
  if (m == 2) md = is_leap(y) ? 29 : 28
  else if (m == 4 || m == 6 || m == 9 || m == 11) md = 30
  else md = 31
  if (d > md) return -1
  if (ss == 60) ss = 59
  return days_from_civil(y, m, d) * 86400 + hh * 3600 + mm * 60 + ss
}
BEGIN {
  mode = ENVIRON["AO_MODE"]
  since = ENVIRON["AO_SINCE"]
  ftype = ENVIRON["AO_FILTER_TYPE"]
  fto = ENVIRON["AO_FILTER_TO"]
  tail_n = ENVIRON["AO_TAIL_N"]
  compact = ENVIRON["AO_COMPACT"]
  now_epoch = ENVIRON["AO_NOW_EPOCH"] + 0
  stale_min = ENVIRON["AO_STALE"] + 0
  offline_min = ENVIRON["AO_OFFLINE"] + 0
  since_seen = (since == "") ? 1 : 0
  m = 0
}
{
  if ($0 == "" || substr($0, 1, 1) != "{") next
  if (!parse_obj($0)) next
  if (mode == "field") {
    k = ENVIRON["AO_KEY"]
    if (k in fields) printf "%s\n", fields[k]
    exit
  }
  if (mode == "peers") {
    p_from = clean_str(fields["from"])
    if (p_from == "") next
    p_ts = clean_str(fields["ts"])
    ep = iso_to_epoch(p_ts)
    if (ep < 0) next
    if (!(p_from in peer_ep) || ep >= peer_ep[p_from]) {
      peer_ep[p_from] = ep
      p_model = clean_str(fields["model"])
      peer_model[p_from] = (p_model != "") ? p_model : "-"
      peer_type[p_from] = clean_str(fields["type"])
      peer_ts[p_from] = p_ts
    }
    next
  }
  if (!since_seen) {
    if (fields["id"] == since) since_seen = 1
    next
  }
  if (ftype != "" && fields["type"] != ftype) next
  if (fto != "") {
    to_ok = 0
    for (i = 1; i <= to_count; i++) {
      if (to_elems[i] == fto) { to_ok = 1; break }
    }
    if (!to_ok) next
  }
  m++
  if (compact == "true") {
    ev = (fields["evidence_ref"] != "") ? (" (" fields["evidence_ref"] ")") : ""
    out_lines[m] = sprintf("[%s] %s %s->%s %s %s | %s%s",
      fields["ts"], fields["id"], fields["from"], fields["to"],
      fields["type"], fields["ref"], fields["summary"], ev)
  } else {
    out_lines[m] = $0
  }
}
END {
  if (mode == "field") exit
  if (mode == "peers") {
    pn = 0
    for (k in peer_ep) { pn++; pkeys[pn] = k }
    for (i = 2; i <= pn; i++) {
      kv = pkeys[i]; j = i - 1
      while (j >= 1 && pkeys[j] > kv) { pkeys[j + 1] = pkeys[j]; j-- }
      pkeys[j + 1] = kv
    }
    for (i = 1; i <= pn; i++) {
      k = pkeys[i]
      diff = now_epoch - peer_ep[k]
      age_min = (diff <= 0) ? 0 : int(diff / 60)
      if (age_min < stale_min) st = "online"
      else if (age_min < offline_min) st = "stale"
      else st = "offline"
      printf "%s\n%s\n%s\n%d\n%s\n%s\n", k, peer_model[k], st, age_min, peer_type[k], peer_ts[k]
    }
    exit
  }
  if (tail_n != "") {
    tn = tail_n + 0
    if (tn <= 0) exit
    start = (m > tn) ? (m - tn + 1) : 1
  } else {
    start = 1
  }
  for (i = start; i <= m; i++) {
    printf "%s\n", out_lines[i]
  }
}
AWK_EOF

# Extract a top-level JSON value for KEY from a single compact line.
json_field() { # $1 = line, $2 = key
  if command -v python3 >/dev/null 2>&1; then
    printf '%s\n' "$1" | python3 -c '
import json, sys
key = sys.argv[1]
try:
    obj = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
if not isinstance(obj, dict):
    sys.exit(0)
val = obj.get(key, "")
if isinstance(val, list):
    val = ",".join(str(x) for x in val)
elif val is None:
    val = ""
else:
    val = str(val)
sys.stdout.write(val + "\n")
' "$2" 2>/dev/null || true
  else
    printf '%s\n' "$1" | AO_MODE=field AO_KEY="$2" awk "$PEER_JSON_AWK" 2>/dev/null || true
  fi
}

do_read() {
  if [[ -n "$TAIL_N" ]]; then
    [[ "$TAIL_N" =~ ^[0-9]+$ ]] || die "--tail must be a non-negative integer"
  fi
  resolve_file
  ensure_file_for_read
  [[ -f "$FILE" ]] || return 0
  if [[ -n "$TAIL_N" && "$TAIL_N" -eq 0 ]]; then
    return 0
  fi

  if command -v python3 >/dev/null 2>&1; then
    AO_SINCE="$SINCE" AO_FILTER_TYPE="$FILTER_TYPE" AO_FILTER_TO="$FILTER_TO" \
      AO_TAIL_N="$TAIL_N" AO_COMPACT="$COMPACT" \
      python3 -c '
import json, os, sys

since = os.environ.get("AO_SINCE", "")
ftype = os.environ.get("AO_FILTER_TYPE", "")
fto = os.environ.get("AO_FILTER_TO", "")
tail_s = os.environ.get("AO_TAIL_N", "")
compact = os.environ.get("AO_COMPACT", "false") == "true"

since_seen = (since == "")
matched = []
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
    for raw in fh:
        line = raw.rstrip("\r\n")
        if not line or not line.startswith("{"):
            continue
        try:
            obj = json.loads(line)
        except Exception:
            continue
        if not isinstance(obj, dict):
            continue
        if not since_seen:
            if str(obj.get("id", "")) == since:
                since_seen = True
            continue
        if ftype and str(obj.get("type", "")) != ftype:
            continue
        if fto:
            to_val = obj.get("to", [])
            if not isinstance(to_val, list) or fto not in [str(x) for x in to_val]:
                continue
        matched.append((line, obj))

if tail_s:
    tn = int(tail_s)
    if tn <= 0:
        sys.exit(0)
    matched = matched[-tn:]

for line, obj in matched:
    if compact:
        to_val = obj.get("to", [])
        to_csv = ",".join(str(x) for x in to_val) if isinstance(to_val, list) else str(to_val or "")
        ev = str(obj.get("evidence_ref", "") or "")
        ev_part = " (" + ev + ")" if ev else ""
        sys.stdout.write("[%s] %s %s->%s %s %s | %s%s\n" % (
            str(obj.get("ts", "") or ""),
            str(obj.get("id", "") or ""),
            str(obj.get("from", "") or ""),
            to_csv,
            str(obj.get("type", "") or ""),
            str(obj.get("ref", "") or ""),
            str(obj.get("summary", "") or ""),
            ev_part,
        ))
    else:
        sys.stdout.write(line + "\n")
' "$FILE"
  else
    AO_MODE=read AO_SINCE="$SINCE" AO_FILTER_TYPE="$FILTER_TYPE" AO_FILTER_TO="$FILTER_TO" \
      AO_TAIL_N="$TAIL_N" AO_COMPACT="$COMPACT" \
      awk "$PEER_JSON_AWK" "$FILE"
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
  local dir tmp
  dir="$(dirname "$FILE")"
  [[ ! -L "$dir" ]] || refuse "Refusing: $dir is a symlink"
  [[ -d "$dir" ]] || die "parent directory does not exist: $dir"
  acquire_lock
  ensure_file_for_read
  [[ -f "$FILE" ]] || { release_any_lock; return 0; }
  tmp="$(mktemp "$dir/.peer_comms.jsonl.XXXXXX")" || { release_any_lock; die "mktemp failed in $dir"; }
  chmod 600 -- "$tmp" 2>/dev/null || true
  if ! tail -n "$KEEP" -- "$FILE" > "$tmp" || ! mv -f -- "$tmp" "$FILE"; then
    rm -f -- "$tmp"; release_any_lock; die "failed to rotate $FILE"
  fi
  chmod 600 -- "$FILE" 2>/dev/null || true
  if [[ "$USE_TMP" == true ]]; then assert_safe_node "$FILE"; fi
  release_any_lock
}

# -----------------------------------------------------------------------------
# peers
# -----------------------------------------------------------------------------
do_peers() {
  [[ "$STALE" =~ ^[0-9]+$ ]] || die "--stale must be a non-negative integer"
  STALE=$((10#$STALE))
  if [[ -z "$OFFLINE" ]]; then
    OFFLINE=$((STALE * 3))
  else
    [[ "$OFFLINE" =~ ^[0-9]+$ ]] || die "--offline must be a non-negative integer"
    OFFLINE=$((10#$OFFLINE))
  fi

  local now_epoch
  if [[ -n "${PEER_MSG_NOW_EPOCH:-}" ]]; then
    [[ "${PEER_MSG_NOW_EPOCH}" =~ ^[0-9]+$ ]] || die "PEER_MSG_NOW_EPOCH must be a non-negative integer"
    now_epoch=$((10#${PEER_MSG_NOW_EPOCH}))
  else
    now_epoch="$(date -u +%s)"
  fi

  resolve_file
  ensure_file_for_read
  [[ -f "$FILE" && -s "$FILE" ]] || return 0

  local raw_out
  if command -v python3 >/dev/null 2>&1; then
    raw_out="$(AO_NOW_EPOCH="$now_epoch" AO_STALE="$STALE" AO_OFFLINE="$OFFLINE" \
      python3 -c '
import json, os, re, sys
from datetime import datetime, timezone

now_epoch = int(os.environ["AO_NOW_EPOCH"])
stale_min = int(os.environ["AO_STALE"])
offline_min = int(os.environ["AO_OFFLINE"])
TS_RE = re.compile(r"^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:Z| UTC)?$")
EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)

def parse_ts(ts):
    m = TS_RE.match(ts)
    if not m:
        return None
    y, mo, d, hh, mm, ss = (int(x) for x in m.groups())
    if ss == 60:
        ss = 59
    try:
        dt = datetime(y, mo, d, hh, mm, ss, tzinfo=timezone.utc)
    except ValueError:
        return None
    return int((dt - EPOCH).total_seconds())

def clean(v):
    return ("" if v is None else str(v)).replace("\r", " ").replace("\n", " ")

peers = {}
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
    for raw in fh:
        line = raw.rstrip("\r\n")
        if not line or not line.startswith("{"):
            continue
        try:
            obj = json.loads(line)
        except Exception:
            continue
        if not isinstance(obj, dict):
            continue
        p_from = clean(obj.get("from", ""))
        if not p_from:
            continue
        p_ts = clean(obj.get("ts", ""))
        ep = parse_ts(p_ts)
        if ep is None:
            continue
        prev = peers.get(p_from)
        if prev is None or ep >= prev["epoch"]:
            p_model = clean(obj.get("model", "")) or "-"
            p_type = clean(obj.get("type", ""))
            peers[p_from] = {
                "epoch": ep,
                "model": p_model,
                "type": p_type,
                "ts": p_ts,
            }

for name in sorted(peers.keys()):
    rec = peers[name]
    age_min = (now_epoch - rec["epoch"]) // 60
    if age_min < 0:
        age_min = 0
    if age_min < stale_min:
        state = "online"
    elif age_min < offline_min:
        state = "stale"
    else:
        state = "offline"
    sys.stdout.write("%s\n%s\n%s\n%d\n%s\n%s\n" % (
        name, rec["model"], state, age_min, rec["type"], rec["ts"]
    ))
' "$FILE")"
  else
    raw_out="$(LC_ALL=C AO_MODE=peers AO_NOW_EPOCH="$now_epoch" AO_STALE="$STALE" AO_OFFLINE="$OFFLINE" \
      awk "$PEER_JSON_AWK" "$FILE")"
  fi

  [[ -n "$raw_out" ]] || return 0

  local p_from p_model p_state p_age p_type p_ts out_line
  while IFS= read -r p_from && IFS= read -r p_model && IFS= read -r p_state \
        && IFS= read -r p_age && IFS= read -r p_type && IFS= read -r p_ts; do
    if has_secret "$p_from"; then p_from="<redacted>"; fi
    if has_secret "$p_model"; then p_model="<redacted>"; fi
    if has_secret "$p_type"; then p_type="<redacted>"; fi
    if has_secret "$p_ts"; then p_ts="<redacted>"; fi
    out_line="peer=${p_from} model=${p_model} state=${p_state} age=${p_age}m last_type=${p_type} last_ts=${p_ts}"
    if has_secret "$out_line"; then
      out_line="peer=<redacted> model=- state=${p_state} age=${p_age}m last_type=<redacted> last_ts=<redacted>"
    fi
    printf '%s\n' "$out_line"
  done <<< "$raw_out"
}

case "$ACTION" in
  send)   do_send ;;
  read)   do_read ;;
  rotate) do_rotate ;;
  peers)  do_peers ;;
esac
